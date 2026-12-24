class TransactionImport < Import
  SURE_EXPORT_SETTINGS = {
    amount_type_strategy: "signed_amount",
    signage_convention: "inflows_negative",
    date_format: "%Y-%m-%d",
    number_format: "1,234.56",
    rows_to_skip: 0
  }.freeze

  # The column label for each column of Family::DataExporter::TRANSACTIONS_CSV_HEADERS, in its order.
  SURE_EXPORT_LABELS = %i[
    date_col_label account_col_label amount_col_label name_col_label
    category_col_label tags_col_label notes_col_label currency_col_label
  ].zip(Family::DataExporter::TRANSACTIONS_CSV_HEADERS).to_h.freeze

  def import!
    transaction do
      mappings.each(&:create_mappable!)

      new_transactions = []
      updates_by_entry_id = {}

      transactions = transactions_from_rows
      existing_transactions = Account::UnlinkedTransactionIndex.new(
        transactions.map { |attributes| attributes[:account] }.uniq,
        dates: Range.new(*transactions.map { |attributes| attributes[:date] }.minmax)
      )

      transactions.each do |attributes|
        # An entry is claimed at most once per import, so identical rows within
        # the CSV are all imported as separate transactions.
        duplicate_entry_id = existing_transactions.claim(**attributes.slice(:account, :date, :amount, :currency, :name))

        if duplicate_entry_id
          updates_by_entry_id[duplicate_entry_id] = attributes
        else
          # Create new transaction (no duplicate found)
          # Mark as import_locked to protect from provider sync overwrites
          new_transactions << Transaction.new(
            category: attributes[:category],
            tags: attributes[:tags],
            entry: Entry.new(
              **attributes.slice(:account, :date, :amount, :name, :currency, :notes),
              import: self,
              import_locked: true
            )
          )
        end
      end

      update_existing_entries!(updates_by_entry_id)

      # Bulk import new transactions
      Transaction.import!(new_transactions, recursive: true) if new_transactions.any?
    end
  end

  def required_column_keys
    %i[date amount]
  end

  def column_keys
    base = %i[date amount name currency category tags notes]
    base.unshift(:account) if account.nil?
    base
  end

  def mapping_steps
    base = [ Import::CategoryMapping, Import::TagMapping ]
    base << Import::AccountMapping if account.nil?
    base
  end

  def selectable_amount_type_values
    return [] if entity_type_col_label.nil?

    csv_rows.map { |row| row[entity_type_col_label] }.uniq
  end

  def csv_template
    template = <<~CSV
      date*,amount*,name,currency,category,tags,account,notes
      2024-05-15,-45.99,Grocery Store,USD,Food,groceries|essentials,Checking Account,Monthly grocery run
      2024-05-16,1500.00,Salary,,Income,,Main Account,
      2024-05-17,-12.50,Coffee Shop,,,coffee,,
    CSV

    csv = CSV.parse(template, headers: true)
    csv.delete("account") if account.present?
    csv
  end

  # Sure's own transactions.csv export keeps the stored sign (outflows positive),
  # ISO dates and plain decimals, so a re-import of it needs matching settings.
  # Call after assigning a new raw_file_str and before saving it.
  def preset_for_uploaded_csv
    if sure_export_csv?(raw_file_str, col_sep)
      assign_attributes(SURE_EXPORT_SETTINGS)
    elsif sure_export_csv?(raw_file_str_was, col_sep_was)
      assign_attributes(amount_type_strategy: "signed_amount", signage_convention: "inflows_positive", date_format: family.date_format)
    end
  end

  # A template from another bank's file would bring its own sign, formats,
  # column names and skipped rows, none of which fit a Sure export.
  def apply_template!(import_template)
    return super unless sure_export_csv?(raw_file_str, col_sep)

    update!(template_attributes(import_template).merge(SURE_EXPORT_SETTINGS.stringify_keys, sure_export_labels.stringify_keys))
  end

  private
    # Each row's transaction as attributes, with its mapped records resolved.
    def transactions_from_rows
      accounts = mappings.accounts.mappables
      categories = mappings.categories.mappables
      tags = mappings.tags.mappables

      rows.map.with_index(1) do |row, row_number|
        mapped_account = account || accounts[row.account]

        # Guard against nil account - this happens when an account name in CSV is not mapped
        if mapped_account.nil?
          account_name = row.account.presence || "(blank)"
          error_message = "Row #{row_number}: Account '#{account_name}' is not mapped to an existing account. " \
                         "Please map this account in the import configuration."
          errors.add(:base, error_message)
          raise Import::MappingError, error_message
        end

        {
          account: mapped_account,
          category: categories[row.category],
          tags: row.tags_list.filter_map { |tag| tags[tag] },
          date: row.date_iso.to_date,
          amount: row.signed_amount,
          name: row.name,
          # Use account's currency when no currency column was mapped in CSV, with family currency as fallback
          currency: currency_col_label.present? ? row.currency : (mapped_account.currency.presence || family.currency),
          notes: row.notes
        }
      end
    end

    # Updates existing transactions instead of creating new ones. Each keeps
    # its original import (if any): the entry belongs to whoever created it, so
    # reverting or deleting this import must not destroy it.
    def update_existing_entries!(updates_by_entry_id)
      Entry.where(id: updates_by_entry_id.keys).preload(entryable: :tags).each do |entry|
        category, tags, notes = updates_by_entry_id.fetch(entry.id).values_at(:category, :tags, :notes)

        entry.transaction.category = category if category.present?
        entry.transaction.tags = tags if tags.any?
        entry.notes = notes if notes.present?
        entry.import_locked = true  # Protect from provider sync overwrites

        entry.transaction.save!
        entry.save!
      end
    end

    def sure_export_csv?(csv_str, separator)
      # A dropped file is read as binary bytes; read it as UTF-8 so a BOM or
      # non-ASCII characters elsewhere in the file cannot raise.
      headers = header_record(utf8_without_bom(csv_str), separator).map { |header| export_header_key(header) }
      headers.any? && (Family::DataExporter::TRANSACTIONS_CSV_HEADERS - headers).empty?
    end

    # Column labels must match the parsed headers exactly, which keep a BOM and
    # the file's own spelling (e.g. "Date"), so map each export column to it.
    # Read from the file itself: a Sure export skips no rows, whatever
    # rows_to_skip the import had before the template reset it.
    def sure_export_labels
      headers = header_record(raw_file_str, col_sep)
      SURE_EXPORT_LABELS.transform_values do |label|
        headers.find { |header| export_header_key(header) == label } || label
      end
    end

    # The first CSV record, read like Import.parse_csv_str reads headers:
    # leading blank lines are skipped and a quoted field may span lines.
    def header_record(csv_str, separator)
      CSV.new(csv_str.to_s.strip, col_sep: separator.presence || ",", liberal_parsing: true).shift.to_a
    rescue CSV::MalformedCSVError
      []
    end

    def export_header_key(header)
      utf8_without_bom(header).strip.downcase
    end

    def utf8_without_bom(str)
      str.to_s.dup.force_encoding(Encoding::UTF_8).scrub.delete_prefix("\uFEFF")
    end
end

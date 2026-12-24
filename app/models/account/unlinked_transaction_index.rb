# The manual and CSV-imported transactions of some accounts, loaded once, for a
# caller matching many rows. Each claim returns the entry
# Account::ProviderImportAdapter#find_duplicate_transaction would for that row,
# and hands an entry out only once.
class Account::UnlinkedTransactionIndex
  # @param accounts [Array<Account>]
  # @param dates [Range<Date>] the dates any claim can ask for
  def initialize(accounts, dates:)
    @entries = Entry
      .where(account: accounts, entryable_type: "Transaction", external_id: nil, parent_entry_id: nil, date: dates)
      .order(:created_at)
      .pluck(:account_id, :date, :amount, :currency, :id, :name)
      .each_with_object({}) do |(account_id, date, amount, currency, id, name), entries|
        (entries[[ account_id, date, amount, currency ]] ||= []) << [ id, name ]
      end
  end

  # @param name [String, nil] matches any name when blank
  # @return [String, nil] the id of the oldest matching entry not claimed yet
  def claim(account:, date:, amount:, currency:, name:)
    candidates = @entries[[ account.id, date, stored_amount(amount), currency ]]
    position = candidates&.index { |_id, entry_name| name.blank? || entry_name == name }
    candidates.delete_at(position).first if position
  end

  private
    # As the column stores it. Adding zero turns -0, which hashes apart from 0,
    # into 0.
    def stored_amount(amount)
      Entry.type_for_attribute(:amount).cast(amount) + 0
    end
end

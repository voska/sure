require "test_helper"

class Account::UnlinkedTransactionIndexTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @account = accounts(:depository)
    @date = Date.new(2025, 3, 10)
  end

  test "claims the entries find_duplicate_transaction finds, oldest first and once each" do
    create(name: "Coffee", amount: 5, created_at: 1.day.ago)
    create(name: "Coffee", amount: 5, created_at: 3.days.ago)
    create(name: "Tea", amount: 5, created_at: 2.days.ago)
    create(name: "Coffee", amount: 5, date: @date + 1)
    create(name: "Coffee", amount: 5, currency: "EUR")
    create(name: "Coffee", amount: 5, external_id: "ext", source: "plaid")
    create(name: "Coffee", amount: 5, account: accounts(:credit_card))
    create(name: "Free", amount: 0)

    lookups = [
      { amount: 5, name: "Coffee" },
      { amount: BigDecimal("5.00001"), name: "Coffee" },
      { amount: 5, name: "Coffee" },
      { amount: 5, name: "" },
      { amount: 5, name: nil },
      { amount: 0 * BigDecimal("-1"), name: "Free" },
      { amount: BigDecimal("-0"), name: "Free" },
      { amount: 5, name: "Coffee", currency: "EUR" },
      { amount: 5, name: "Coffee", currency: "GBP" }
    ]

    index = Account::UnlinkedTransactionIndex.new([ @account ], dates: @date..@date)
    adapter = Account::ProviderImportAdapter.new(@account)
    claimed = Set.new
    expected = lookups.map do |lookup|
      adapter.find_duplicate_transaction(date: @date, currency: "USD", exclude_entry_ids: claimed, **lookup)&.id.tap { |id| claimed << id if id }
    end

    assert_equal expected, lookups.map { |lookup| index.claim(account: @account, date: @date, currency: "USD", **lookup) }
    assert_equal 5, expected.compact.size
  end

  test "never claims a part of a split" do
    parent = create(name: "Dinner", amount: 30)
    parent.split!([ { name: "Mine", amount: 10 }, { name: "Theirs", amount: 20 } ])

    index = Account::UnlinkedTransactionIndex.new([ @account ], dates: @date..@date)

    assert_nil index.claim(account: @account, date: @date, amount: 10, currency: "USD", name: "Mine")
    assert_equal parent.id, index.claim(account: @account, date: @date, amount: 30, currency: "USD", name: "Dinner")
  end

  private
    def create(account: @account, date: @date, currency: "USD", **attributes)
      create_transaction(account: account, date: date, currency: currency, **attributes)
    end
end

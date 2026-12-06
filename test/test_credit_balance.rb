# frozen_string_literal: true

require "test_helper"
require "invoicehn/test_support/memory"

# Notas de Crédito against a Factura in the store (CreditBalance, 0.4.0):
# balance control, the line rounding adjustment and the closing of a rate.
class TestCreditBalance < Minitest::Test
  include Invoicehn::TestHelpers

  RTN = "05019005123456"

  def setup
    @store = Invoicehn::TestSupport::MemoryStore.new(issuer: build_issuer)
    %w[01 06 07].each do |type|
      @store.add_authorization(
        build_authorization(range_start: "000-001-#{type}-00000001", range_end: "000-001-#{type}-00000500",
                            cai: "CAI-#{type}-0000-0000-0000-0000-00")
      )
    end
    @issuance = Invoicehn::Issuance.new(store: @store, sequence: Invoicehn::TestSupport::MemorySequence.new,
                                        ledger: Invoicehn::TestSupport::MemoryLedger.new)
  end

  def customer = Invoicehn::Customer::Taxpayer.new(name: "Distribuidora del Norte, S.A.", rtn: RTN)

  def line(quantity, price, treatment: :exento, description: "Queso seco (libra)", discount: nil)
    Invoicehn::LineItem.new(description: description, quantity: BigDecimal(quantity.to_s), unit_price: hnl(price),
                            treatment: treatment, discount: discount && hnl(discount))
  end

  def factura(*lines, included: true)
    @issuance.issue(customer: customer, line_items: lines, prices_include_isv: included)
  end

  def nota(factura, *lines)
    @issuance.issue_credit_note(reference: factura.correlative.to_s, motivo: "Devolución",
                                customer: customer, line_items: lines)
  end

  def bucket_sum(notes, treatment, field)
    notes.map { |n| n.summary.bucket_for(treatment).public_send(field) }.sum(hnl("0"))
  end

  # --- the line adjustment ---------------------------------------------------

  def test_five_partial_notes_credit_exactly_what_the_factura_charged
    original = factura(line("1.25", "33.33")) # 41.6625 → 41.66
    notes = Array.new(5) { nota(original, line("0.25", "33.33")) } # 8.3325 → 8.33 each

    assert_equal hnl("41.66"), original.total
    assert_equal original.total, notes.map(&:total).sum(hnl("0"))
    notes.each { |n| assert_operator n.line_items.first.adjustment.amount.abs, :<=, BigDecimal("0.01") }
  end

  def test_three_notes_that_would_overshoot_still_add_up
    original = factura(line("1.5", "33.33")) # 49.995 → 50.00
    notes = Array.new(3) { nota(original, line("0.5", "33.33")) } # 16.665 → 16.67 each = 50.01

    assert_equal hnl("50.00"), notes.map(&:total).sum(hnl("0"))
  end

  def test_a_line_with_discount_returned_in_parts
    original = factura(line("1.5", "33.33", discount: "0.07")) # 49.925 → 49.93
    notes = [nota(original, line("0.5", "33.33", discount: "0.02")),
             nota(original, line("0.5", "33.33", discount: "0.03")),
             nota(original, line("0.5", "33.33", discount: "0.02"))]

    assert_equal original.total, notes.map(&:total).sum(hnl("0"))
  end

  def test_the_adjustment_survives_a_reload
    original = factura(line("1.25", "33.33"))
    notes = Array.new(5) { nota(original, line("0.25", "33.33")) }

    notes.each do |n|
      found = @store.find(n.correlative)
      assert_equal n.to_h, found.to_h
      assert_equal n.total, found.total
    end
    assert(notes.any? { |n| n.to_h["line_items"].first.key?("adjustment") })
  end

  def test_an_unadjusted_note_serialises_as_before
    original = factura(line("2", "10.00"))
    n = nota(original, line("1", "10.00"))

    refute n.line_items.first.adjusted?
    refute n.to_h["line_items"].first.key?("adjustment")
    refute n.to_h.key?("rate_closing")
  end

  # --- balance control -------------------------------------------------------

  def test_refuses_to_return_more_than_was_sold
    original = factura(line("1", "10.00"))
    nota(original, line("0.6", "10.00"))

    error = assert_raises(Invoicehn::ValidationError) { nota(original, line("0.5", "10.00")) }
    assert_match(/queda 0.4/, error.message)
  end

  def test_refuses_a_rebate_larger_than_what_is_left
    original = factura(line("1", "10.00"))
    nota(original, line("1", "8.00", description: "Rebaja"))

    assert_raises(Invoicehn::ValidationError) { nota(original, line("1", "2.01", description: "Rebaja")) }
    assert_equal hnl("2.00"), nota(original, line("1", "2.00", description: "Rebaja")).total
  end

  def test_annulled_notes_give_the_balance_back
    original = factura(line("1", "10.00"))
    first = nota(original, line("1", "10.00"))
    @issuance.annul(first.correlative, reason: "Error")

    assert_equal hnl("10.00"), nota(original, line("1", "10.00")).total
  end

  def test_a_refused_note_consumes_no_number
    original = factura(line("1", "10.00"))
    nota(original, line("1", "10.00"))
    before = @issuance.sequence.issued_count("000-001-06")

    assert_raises(Invoicehn::ValidationError) { nota(original, line("1", "10.00")) }
    assert_equal before, @issuance.sequence.issued_count("000-001-06")
  end

  def test_credit_balance_reports_what_is_left
    original = factura(line("1.25", "33.33"), line("2", "10.00", treatment: :gravado_15, description: "Pasta"))
    nota(original, line("0.25", "33.33"))

    balance = @issuance.credit_balance(original.correlative)
    assert_equal BigDecimal("1"), balance.remaining_quantity(line("1", "33.33"))
    assert_nil balance.remaining_quantity(line("1", "1.00", description: "Otro"))
    assert_equal original.total - hnl("8.33"), balance.remaining_total
  end

  # --- closing a rate --------------------------------------------------------

  def test_returning_a_rate_in_parts_ends_with_the_factura_base_and_isv
    original = factura(line("3", "30.00", treatment: :gravado_18, description: "Cerveza"),
                       line("3", "21.50", treatment: :gravado_15, description: "Arroz"))
    notes = Array.new(3) do
      nota(original, line("1", "30.00", treatment: :gravado_18, description: "Cerveza"),
           line("1", "21.50", treatment: :gravado_15, description: "Arroz"))
    end

    %i[gravado_15 gravado_18].each do |t|
      %i[base isv total].each do |field|
        assert_equal original.summary.bucket_for(t).public_send(field), bucket_sum(notes, t, field), "#{t} #{field}"
      end
    end
    assert notes.last.rate_closing.key?(:gravado_15)
    assert_empty notes.first.rate_closing
  end

  def test_closing_without_isv_included
    original = factura(line("3", "33.33", treatment: :gravado_15, description: "Servicio"), included: false)
    notes = Array.new(3) { nota(original, line("1", "33.33", treatment: :gravado_15, description: "Servicio")) }

    assert_equal original.summary.bucket_for(:gravado_15).base, bucket_sum(notes, :gravado_15, :base)
    assert_equal original.summary.bucket_for(:gravado_15).isv, bucket_sum(notes, :gravado_15, :isv)
    assert(notes.none? { |n| n.line_items.any?(&:adjusted?) })
  end

  def test_the_closing_survives_a_reload
    original = factura(line("3", "21.50", treatment: :gravado_15, description: "Arroz"))
    notes = Array.new(3) { nota(original, line("1", "21.50", treatment: :gravado_15, description: "Arroz")) }

    found = @store.find(notes.last.correlative)
    assert_equal notes.last.to_h, found.to_h
    assert_equal notes.last.summary.bucket_for(:gravado_15).base, found.summary.bucket_for(:gravado_15).base
  end

  # --- where adjustments and closings are allowed ----------------------------

  def test_a_factura_cannot_carry_an_adjustment
    adjusted = line("1", "10.00").with_adjustment(hnl("0.01"))

    error = assert_raises(Invoicehn::ValidationError) { factura(adjusted) }
    assert_match(/sólo una nota de crédito/, error.message)
  end

  def test_an_adjustment_needs_prices_with_isv_included
    assert_raises(Invoicehn::ValidationError) do
      Invoicehn::Invoice.new(correlative: "000-001-06-00000009", issuer: build_issuer, customer: customer,
                             authorization: build_authorization(range_start: "000-001-06-00000001",
                                                                range_end: "000-001-06-00000500"),
                             line_items: [line("1", "10.00").with_adjustment(hnl("0.01"))],
                             reference: Invoicehn::DocumentReference.new(correlative: "000-001-01-00000001",
                                                                         cai: "X", issue_date: Date.today),
                             motivo: "Devolución")
    end
  end

  def test_the_adjustment_is_bounded_and_in_centavos
    assert_raises(Invoicehn::ValidationError) { line("1", "10.00").with_adjustment(hnl("0.03")) }
    assert_raises(Invoicehn::ValidationError) { line("1", "10.00").with_adjustment(hnl("0.005")) }
    assert_equal hnl("-0.02"), line("1", "10.00").with_adjustment(hnl("-0.02")).adjustment
  end

  def test_debit_notes_are_not_settled
    original = factura(line("1", "10.00"))
    debit = @issuance.issue_debit_note(reference: original.correlative.to_s, motivo: "Intereses",
                                       customer: customer, line_items: [line("1", "50.00", description: "Interés")])

    assert_equal hnl("50.00"), debit.total
  end

  def test_a_store_without_credit_notes_for_behaves_as_before
    store = Class.new(Invoicehn::TestSupport::MemoryStore) { undef_method :credit_notes_for }
                 .new(issuer: build_issuer, authorizations: @store.authorizations_for("000-001-01") +
                                                            @store.authorizations_for("000-001-06"))
    issuance = Invoicehn::Issuance.new(store: store, sequence: Invoicehn::TestSupport::MemorySequence.new,
                                       ledger: Invoicehn::TestSupport::MemoryLedger.new)
    original = issuance.issue(customer: customer, line_items: [line("1.25", "33.33")], prices_include_isv: true)
    notes = Array.new(5) do
      issuance.issue_credit_note(reference: original.correlative.to_s, motivo: "Devolución", customer: customer,
                                 line_items: [line("0.25", "33.33")])
    end

    assert_equal hnl("41.65"), notes.map(&:total).sum(hnl("0"))
    assert_nil issuance.credit_balance(original.correlative)
  end

  # --- the cumulative rule over many random returns ---------------------------

  def test_random_partial_returns_always_add_up
    rng = Random.new(504)
    40.times do
      cents = rng.rand(1..9_999)
      price = format("%<l>d.%<c>02d", l: cents / 100, c: cents % 100)
      total_m = rng.rand(1..4_000)
      original = factura(line(BigDecimal(total_m) / 1000, price))
      left = total_m
      notes = []
      while left.positive?
        part = [rng.rand(1..[left, 900].min), left].min
        notes << nota(original, line(BigDecimal(part) / 1000, price))
        left -= part
      end

      assert_equal original.total, notes.map(&:total).sum(hnl("0")), "precio #{price}, #{total_m} milésimas"
    end
  end
end

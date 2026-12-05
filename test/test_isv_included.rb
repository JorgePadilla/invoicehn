# frozen_string_literal: true

require "test_helper"

# Prices that already include ISV: the shelf price a consumer pays. The tax is
# taken out of the amount, never added to it, so the invoice total equals the
# sum of the prices charged. See TaxSummary for the calculation.
class TestIsvIncluded < Minitest::Test
  RATES = { gravado_15: "1.15", gravado_18: "1.18" }.freeze

  def line(price, treatment: :gravado_15, quantity: 1, discount: nil)
    Invoicehn::LineItem.new(description: "Artículo", quantity: quantity, unit_price: hnl(price),
                            discount: discount && hnl(discount), treatment: treatment)
  end

  def included(*lines) = Invoicehn::TaxSummary.new(lines, prices_include_isv: true)
  def excluded(*lines) = Invoicehn::TaxSummary.new(lines)

  def round(value) = value.round(2, BigDecimal::ROUND_HALF_UP)

  # The case that motivated the mode: taxing the backed-out base again prints
  # L 10.01 for a L 10.00 product.
  def test_a_ten_lempira_product_costs_ten_lempiras
    s = included(line("10.00"))

    assert_equal hnl("8.70"), s.subtotal
    assert_equal hnl("1.30"), s.isv_total
    assert_equal hnl("10.00"), s.total

    assert_equal hnl("10.01"), excluded(line("8.70")).total
  end

  # Every amount from L 0.01 to L 1,000.00, at both rates, through TaxSummary:
  # the total is the price, and the ISV is the Art. 9 rounding of the tax the
  # price contains (price × rate ÷ (1 + rate)), computed here independently.
  def test_every_amount_up_to_a_thousand_lempiras_reconciles
    RATES.each do |treatment, divisor|
      rate = BigDecimal(divisor) - 1

      (1..100_000).each do |cents|
        price = BigDecimal(cents) / 100
        bucket = included(line(price.to_s("F"), treatment: treatment)).bucket_for(treatment)

        assert_equal hnl(price.to_s("F")), bucket.total
        assert_equal round(price * rate / BigDecimal(divisor)), bucket.isv.amount,
                     "#{treatment} L #{price.to_s("F")}"
      end
    end
  end

  def test_a_mixed_cart_totals_the_sum_of_its_shelf_prices
    s = included(line("85.00", treatment: :exento, quantity: 2),
                 line("78.50"), line("64.00"), line("35.00", treatment: :gravado_18, quantity: 6))

    assert_equal hnl("522.50"), s.total
    assert_equal hnl("170.00"), s.bucket_for(:exento).base
    assert_equal hnl("142.50"), s.bucket_for(:gravado_15).total
    assert_equal hnl("210.00"), s.bucket_for(:gravado_18).total
    assert_equal s.total, s.gross - s.discount + s.isv_total
  end

  # Each line's value is rounded to centavos before it is summed, so the total
  # equals the sum of the values printed in the detail.
  def test_fractional_quantities_total_the_printed_line_values
    lines = [line("22.00", quantity: "0.333"), line("22.00", quantity: "0.333")]
    invoice = build_invoice(line_items: lines, prices_include_isv: true)

    assert_equal([hnl("7.33"), hnl("7.33")], lines.map { |l| invoice.line_value(l) })
    assert_equal hnl("14.66"), invoice.total
  end

  # The summary shows gross and discount without ISV, so the printed figures
  # still add up: Subtotal − Descuentos + ISV = TOTAL.
  def test_discounts_reduce_the_amount_paid_and_the_summary_adds_up
    s = included(line("100.00", discount: "10.00"))

    assert_equal hnl("90.00"), s.total
    assert_equal hnl("78.26"), s.subtotal
    assert_equal hnl("11.74"), s.isv_total
    assert_equal hnl("86.96"), s.gross
    assert_equal hnl("8.70"), s.discount
    assert_equal s.total, s.gross - s.discount + s.isv_total
  end

  def test_untaxed_lines_are_the_same_in_both_modes
    lines = [line("50.00", treatment: :exento), line("20.00", treatment: :exonerado, discount: "5.00")]

    assert_equal excluded(*lines).to_h["buckets"], included(*lines).to_h["buckets"]
  end

  # --- the flag survives every path that rebuilds a document ----------------

  def test_the_flag_survives_annulment_and_serialization
    invoice = build_invoice(line_items: [line("10.00")], prices_include_isv: true)
    annulled = invoice.annul(reason: "Error en la cantidad")
    restored = Invoicehn::Invoice.from_h(invoice.to_h)

    assert_equal hnl("10.00"), invoice.total
    assert_predicate annulled, :prices_include_isv?
    assert_equal hnl("10.00"), annulled.total
    assert_predicate restored, :prices_include_isv?
    assert_equal invoice.to_h, restored.to_h
  end

  # Documents issued without the option serialize exactly as before.
  def test_default_documents_carry_no_new_keys
    h = build_invoice.to_h

    refute h.key?("prices_include_isv")
    refute h["totals"].key?("prices_include_isv")
    refute_predicate Invoicehn::Invoice.from_h(h), :prices_include_isv?
  end

  def with_issuance
    with_temp_home do |dir|
      config = Invoicehn::Config.new(home: dir)
      config.ensure_home!
      store = Invoicehn::Storage::JsonStore.new(config)
      store.save_issuer(build_issuer)
      %w[01 06].each do |type|
        store.add_authorization(build_authorization(range_start: "000-001-#{type}-00000001",
                                                    range_end: "000-001-#{type}-00000100"))
      end
      yield Invoicehn::Issuance.new(config: config, store: store), store
    end
  end

  def customer = Invoicehn::Customer::Taxpayer.new(name: "Distribuidora del Norte, S.A.", rtn: "05019005123456")

  def credit(issuance, factura, **options)
    issuance.issue_credit_note(reference: factura.correlative.to_s, motivo: "Devolución",
                               customer: customer, line_items: [line("10.00")], **options)
  end

  def test_issuance_accepts_the_option_and_the_store_keeps_it
    with_issuance do |issuance, store|
      factura = issuance.issue(customer: customer, line_items: [line("10.00")], prices_include_isv: true)

      assert_equal hnl("10.00"), factura.total
      assert_predicate store.find(factura.correlative), :prices_include_isv?
      assert_equal hnl("10.00"), store.find(factura.correlative).total
    end
  end

  # A note left unspecified inherits the original's mode: a L 10.00 return
  # credits L 10.00, not L 11.50.
  def test_a_credit_note_inherits_the_mode_of_its_factura
    with_issuance do |issuance, _store|
      factura = issuance.issue(customer: customer, line_items: [line("10.00")], prices_include_isv: true)
      nota = credit(issuance, factura)

      assert_predicate nota, :prices_include_isv?
      assert_equal hnl("10.00"), nota.total
    end
  end

  def test_a_credit_note_with_the_other_mode_is_refused
    with_issuance do |issuance, _store|
      included = issuance.issue(customer: customer, line_items: [line("10.00")], prices_include_isv: true)
      excluded = issuance.issue(customer: customer, line_items: [line("10.00")])

      assert_raises(Invoicehn::ValidationError) { credit(issuance, included, prices_include_isv: false) }
      assert_raises(Invoicehn::ValidationError) { credit(issuance, excluded, prices_include_isv: true) }
      assert_equal hnl("10.00"), credit(issuance, included, prices_include_isv: true).total
      refute_predicate credit(issuance, excluded), :prices_include_isv?
    end
  end

  # --- printing --------------------------------------------------------------

  def test_the_text_renderer_shows_the_legend_and_the_shelf_values
    text = Invoicehn::Renderers::Text.new(build_invoice(line_items: [line("10.00")], prices_include_isv: true)).render

    assert_includes text, "con ISV incluido"
    assert_match(/10\.00\s*\n/, text)
    refute_includes Invoicehn::Renderers::Text.new(build_invoice).render, "con ISV incluido"
  end

  def test_the_pdf_renderer_shows_the_legend_and_the_shelf_values
    require "pdf-reader"
    require "stringio"
    invoice = build_invoice(line_items: [line("10.00")], prices_include_isv: true)
    data = Invoicehn::Renderers::Pdf.new(invoice).render
    text = PDF::Reader.new(StringIO.new(data)).pages.map(&:text).join("\n").gsub(/\s+/, " ")

    assert_includes text, "con ISV incluido"
    assert_includes text, "8.70"
    assert_includes text, "1.30"
    assert_includes text, "10.00"
  end
end

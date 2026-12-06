# frozen_string_literal: true

module Invoicehn
  # The per-rate breakdown an invoice must display.
  #
  # Art. 11 num. 1 requires:
  #   g) "Discriminación de los valores exentos, exonerados y de los gravados
  #      con alícuota cero, cuando corresponda"
  #   h) "Subtotales sujetos a los impuestos discriminados por tarifa o alícuota"
  #   i) "Discriminación de los impuestos por tarifa o alícuota"
  #   l) "Discriminación de los descuentos y rebajas otorgados" (Acuerdo 725-2018)
  #
  # Acuerdo 725-2018 also added Art. 10 num. 10, "Descuentos y rebajas
  # otorgados", to the *format* requirements. That makes the discounts line part
  # of the invoice layout rather than something shown only when a discount
  # exists — so #discount is always available and the renderers always print it,
  # zero or not.
  #
  # ISV is computed on the summed base per rate and rounded once, rather than
  # rounded per line and then summed. The norm does not settle the question —
  # Ley del ISV Art. 9 speaks of the charge "sobre el precio del artículo
  # vendido o servicio prestado", which reads per item, while Art. 11 lit. h/i
  # require the invoice to *display* a subtotal and a tax per rate. Rounding
  # once per rate is what keeps those printed figures consistent: rounding each
  # line and summing can produce a tax total that does not equal the printed
  # rate times the printed subtotal, and that discrepancy is exactly what an
  # auditor would question. The choice is recorded here because it is a reading
  # of an open point, not a settled rule.
  #
  # == Prices that already include ISV
  #
  # With +prices_include_isv: true+ the unit prices and discounts of the lines
  # are amounts the consumer pays, ISV included — the shelf price of a shop.
  # Each line's value (quantity × price − discount) is rounded to centavos, and
  # per rate:
  #
  #   total = sum of the line values
  #   base  = total ÷ (1 + rate), rounded under Art. 9
  #   ISV   = total − base
  #
  # so the invoice total always equals the sum of the prices charged. ISV is
  # the remainder, and it equals the Art. 9 rounding of the tax contained in
  # the price (total × rate ÷ (1 + rate)): test/test_isv_included.rb checks it
  # for every amount up to L 1,000.00. The cost of that guarantee is that the
  # printed ISV can differ by one centavo from the printed rate times the
  # printed base.
  #
  # The bucket's +gross+ and +discount+ are shown without ISV, like +base+, so
  # the printed summary still adds up: Subtotal − Descuentos + ISV = TOTAL.
  #
  # == Closing a rate (notes only)
  #
  # Each Nota de Crédito splits its own total into base and ISV, so a sale
  # returned in several notes can leave base and ISV one centavo away from the
  # Factura's even when the totals match. +closing+ carries, per treatment, the
  # base and ISV of the note that returns the last of that rate: what the
  # Factura showed minus what the earlier notes credited (CreditBalance). With
  # prices that include ISV the closing base + ISV must equal the bucket's total,
  # so only the split changes; without ISV, the closing figures replace the
  # computed ones.
  class TaxSummary
    # One row of the breakdown: everything the document must show for a single
    # tax treatment.
    Bucket = Struct.new(:treatment, :gross, :discount, :base, :isv, keyword_init: true) do
      def total = base + isv
      def empty? = gross.zero? && discount.zero?
      def to_s = "#{treatment}: base #{base}, ISV #{isv}"

      def to_h
        {
          "treatment" => treatment.key.to_s,
          "label" => treatment.label,
          "rate" => treatment.rate.to_s("F"),
          "gross" => gross.to_h,
          "discount" => discount.to_h,
          "base" => base.to_h,
          "isv" => isv.to_h
        }
      end
    end

    attr_reader :currency, :buckets

    # @param closing [Hash{Symbol => Hash}] treatment key => { base: Money,
    #   isv: Money }, see "Closing a rate".
    def initialize(line_items, currency: "HNL", prices_include_isv: false, closing: {})
      @currency = currency
      @prices_include_isv = prices_include_isv ? true : false
      @closing = closing || {}
      @buckets = build_buckets(Array(line_items))
      freeze
    end

    def prices_include_isv? = @prices_include_isv

    # Only the treatments actually present, in the order the law lists them
    # (exento, exonerado, gravado 0%, then the taxed rates).
    def present_buckets = @buckets.reject(&:empty?)

    def bucket_for(treatment)
      key = TaxTreatment.fetch(treatment).key
      @buckets.find { |b| b.treatment.key == key }
    end

    def gross    = sum_of(:gross)
    def discount = sum_of(:discount)

    # The sum of all bases, taxed and untaxed alike — the invoice's subtotal
    # after discounts and before ISV.
    def subtotal = sum_of(:base)

    def isv_total = sum_of(:isv)

    def total = subtotal + isv_total

    # Art. 11 num. 3: "Para respaldar el crédito fiscal en los casos que la
    # factura sustente ventas exentas y gravadas, se reconocerán únicamente las
    # ventas gravadas." This is the portion of the invoice that supports the
    # buyer's crédito fiscal.
    def credito_fiscal_base
      Money.sum(taxed_buckets.map(&:base), currency: @currency)
    end

    def taxed_buckets = present_buckets.select { |b| b.treatment.taxed? }
    def untaxed_buckets = present_buckets.reject { |b| b.treatment.taxed? }

    # True when the invoice mixes taxed and untaxed supplies, which is the
    # condition Art. 11 num. 3 addresses.
    def mixed_supply?
      taxed_buckets.any? && untaxed_buckets.any?
    end

    def to_h
      {
        "currency" => @currency,
        "buckets" => present_buckets.map(&:to_h),
        "gross" => gross.to_h,
        "discount" => discount.to_h,
        "prices_include_isv" => (true if @prices_include_isv),
        "subtotal" => subtotal.to_h,
        "isv_total" => isv_total.to_h,
        "total" => total.to_h
      }.compact
    end

    private

    def build_buckets(line_items)
      TaxTreatment.all.map do |treatment|
        lines = line_items.select { |item| item.treatment == treatment }
        bucket = @prices_include_isv ? included_bucket(treatment, lines) : excluded_bucket(treatment, lines)
        close(bucket, @closing[treatment.key])
      end.freeze
    end

    def excluded_bucket(treatment, lines)
      gross    = Money.sum(lines.map(&:gross), currency: @currency).round_statutory
      discount = Money.sum(lines.map(&:discount), currency: @currency).round_statutory

      # Rounded once here, then taxed — so the printed ISV equals the printed
      # rate applied to the printed base.
      base = Money.sum(lines.map(&:taxable_base), currency: @currency).round_statutory
      isv  = (base * treatment.rate).round_statutory

      Bucket.new(treatment: treatment, gross: gross, discount: discount, base: base, isv: isv).freeze
    end

    # The closing split replaces base and ISV. The discount shown stays the
    # same and the gross moves with the base, so Subtotal − Descuentos still
    # gives the base.
    def close(bucket, closing)
      return bucket if closing.nil? || bucket.empty?

      base = closing.fetch(:base)
      isv = closing.fetch(:isv)
      if @prices_include_isv && base + isv != bucket.total
        raise ValidationError,
              "el cierre de #{bucket.treatment} (base #{base} + ISV #{isv}) no suma el total de sus líneas " \
              "(#{bucket.total})"
      end
      raise ValidationError, "el cierre de #{bucket.treatment} no puede ser negativo" if base.negative? || isv.negative?

      Bucket.new(treatment: bucket.treatment, gross: base + bucket.discount, discount: bucket.discount,
                 base: base, isv: isv).freeze
    end

    # Prices with ISV included: the tax is taken out of the amount paid, never
    # added to it. Every figure stays a BigDecimal; division keeps full
    # precision until #round_statutory.
    def included_bucket(treatment, lines)
      divisor = BigDecimal(1) + treatment.rate

      total = Money.sum(lines.map(&:included_value), currency: @currency)
      gross_paid = Money.sum(lines.map(&:included_gross), currency: @currency)

      base  = (total / divisor).round_statutory
      isv   = total - base
      gross = (gross_paid / divisor).round_statutory

      Bucket.new(treatment: treatment, gross: gross, discount: gross - base, base: base, isv: isv).freeze
    end

    def sum_of(field)
      Money.sum(@buckets.map { |b| b.public_send(field) }, currency: @currency)
    end
  end
end

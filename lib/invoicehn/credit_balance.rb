# frozen_string_literal: true

module Invoicehn
  # What a Factura has left to credit, given the Notas de Crédito already
  # issued against it, and the settlement of the next note.
  #
  #   balance = CreditBalance.new(factura, notas_emitidas)
  #   balance.remaining_total                # => Money
  #   balance.remaining_quantity(line_item)  # => BigDecimal (same description, price and treatment)
  #   lines, closing = balance.settle(note_lines)
  #
  # == Why
  #
  # No article caps a Nota de Crédito (README, "Las notas exigen el RTN..."),
  # but a note that returns goods the Factura never sold, or more money than it
  # charged, credits the buyer an ISV the seller never collected. Since 0.4.0
  # Issuance refuses such a note when the store can list the earlier notes
  # (`credit_notes_for`).
  #
  # Rounding is the other half. The Factura rounds each line once; a note that
  # returns part of it rounds its own share. Returning 1.25 lb at L 33.33
  # (L 41.66) in five notes of 0.25 lb gives five times L 8.33 = L 41.65. With
  # prices that include ISV, #settle gives every note line the value
  #
  #   round(V × (C + q) ÷ Q) − W
  #
  # where Q and V are the quantity and value of that line on the Factura, C and
  # W what the earlier notes credited of it, and q the quantity being returned.
  # The values telescope: the note that returns the last of the line takes
  # exactly what is left, and every note stays within two centavos of its own
  # quantity × price − discount (LineItem::MAX_ADJUSTMENT). The difference is
  # the line's rounding adjustment.
  #
  # The same happens with base and ISV: each note splits its own total, so a
  # rate returned in several notes can end one centavo away from the Factura's
  # base and ISV. The note that returns the last unit of every line of a rate
  # closes it: its base and ISV are the Factura's minus the earlier notes'.
  #
  # Lines are matched by description, unit price and treatment, the three
  # things the Factura printed for them. A note line that matches none (a
  # rebate, say) is credited by value only: it counts against the totals, but
  # gets no adjustment.
  class CreditBalance
    Line = Struct.new(:quantity, :value, keyword_init: true)

    attr_reader :invoice, :notes

    # @param invoice [Invoice] the Factura.
    # @param notes [Array<Invoice>] documents the store lists for it; anything
    #   that is not an issued Nota de Crédito pointing at the Factura is ignored.
    def initialize(invoice, notes)
      @invoice = invoice
      @notes = Array(notes).select do |note|
        note.credit_note? && note.issued? && note.reference&.correlative.to_s == invoice.correlative.to_s
      end
      @invoiced = lines_of([invoice])
      @credited = lines_of(@notes)
    end

    def prices_include_isv? = @invoice.prices_include_isv?

    def remaining_total = @invoice.total - credited(:total)

    # What is left of one rate: total, base and ISV.
    def remaining_for(treatment)
      treatment = TaxTreatment.fetch(treatment)
      %i[total base isv].to_h do |field|
        original = @invoice.summary.bucket_for(treatment).public_send(field)
        [field, original - credited_in(treatment, field)]
      end
    end

    # How much of a Factura line (matched like #settle does) is left to return,
    # or nil when no line of the Factura matches.
    def remaining_quantity(line_item)
      invoiced = @invoiced[key(line_item)] or return nil
      invoiced.quantity - (@credited[key(line_item)]&.quantity || 0)
    end

    # The note's lines with their rounding adjustments, and the closing figures
    # of the rates it exhausts (Invoice's `rate_closing`). Raises
    # ValidationError when the note returns more than is left.
    #
    # @param line_items [Array<LineItem>]
    # @return [Array(Array<LineItem>, Hash)]
    def settle(line_items)
      running = @credited.transform_values(&:dup)
      settled = line_items.map { |item| settle_line(item, running) }
      closing = closing_for(settled, running)
      check_totals!(settled, closing)
      [settled, closing]
    end

    private

    def settle_line(item, running)
      invoiced = @invoiced[key(item)]
      return item if invoiced.nil?

      done = running[key(item)] ||= Line.new(quantity: BigDecimal(0), value: Money.zero(@invoice.currency))
      after = done.quantity + item.quantity
      if after > invoiced.quantity
        raise ValidationError,
              "#{item.description}: se devuelve #{fmt(item.quantity)} y de la factura " \
              "#{@invoice.correlative} queda #{fmt(invoiced.quantity - done.quantity)}"
      end

      item = item.with_adjustment(adjustment(item, invoiced, done, after)) if prices_include_isv?
      done.quantity = after
      done.value += value_of(item, prices_include_isv?)
      item
    end

    def adjustment(item, invoiced, done, after)
      target = ((invoiced.value * after) / invoiced.quantity).round_statutory - done.value
      natural = item.taxable_base.round_statutory
      limit = Money.new(LineItem::MAX_ADJUSTMENT, @invoice.currency)
      (target - natural).clamp(-limit, limit)
    end

    # A rate is closed when, after this note, every line of the Factura with
    # that treatment has been returned in full.
    def closing_for(settled, running)
      treatments = settled.map(&:treatment).uniq
      treatments.each_with_object({}) do |treatment, closing|
        keys = @invoiced.keys.select { |k| k.last == treatment.key }
        next if keys.empty?
        next unless keys.all? { |k| running[k] && running[k].quantity == @invoiced[k].quantity }

        figures = closing_figures(settled, treatment)
        closing[treatment.key] = figures if figures
      end
    end

    def closing_figures(settled, treatment)
      left = remaining_for(treatment)
      base = left[:base]
      isv = if prices_include_isv?
              Money.sum(settled.select { |i| i.treatment == treatment }.map(&:included_value),
                        currency: @invoice.currency) - base
            else
              left[:isv]
            end
      return nil if base.negative? || isv.negative?

      { base: base, isv: isv }
    end

    def check_totals!(settled, closing)
      summary = TaxSummary.new(settled, currency: @invoice.currency, prices_include_isv: prices_include_isv?,
                                        closing: closing)
      summary.present_buckets.each do |bucket|
        left = remaining_for(bucket.treatment)[:total]
        next if bucket.total <= left

        raise ValidationError,
              "la nota acredita #{bucket.total} de #{bucket.treatment.label} y de la factura " \
              "#{@invoice.correlative} queda #{left} por acreditar"
      end
    end

    def lines_of(documents)
      documents.each_with_object({}) do |document, lines|
        document.line_items.each do |item|
          line = lines[key(item)] ||= Line.new(quantity: BigDecimal(0), value: Money.zero(@invoice.currency))
          line.quantity += item.quantity
          line.value += value_of(item, document.prices_include_isv?)
        end
      end
    end

    def value_of(item, included) = included ? item.included_value : item.taxable_base

    def credited(field) = Money.sum(@notes.map { |n| n.public_send(field) }, currency: @invoice.currency)

    def credited_in(treatment, field)
      Money.sum(@notes.map { |n| n.summary.bucket_for(treatment).public_send(field) }, currency: @invoice.currency)
    end

    def key(item) = [item.description, item.unit_price.amount.to_s("F"), item.treatment.key]

    def fmt(quantity) = quantity.frac.zero? ? quantity.to_i.to_s : quantity.to_s("F")
  end
end

# frozen_string_literal: true

require 'tzinfo'

module Wurk
  module Test
    # Crontab semantics written a second time, the slow and obvious way, sharing
    # no code with Wurk::Cron::Parser: the oracle its next-fire search is held to.
    # Walks real time a quarter hour at a time (no zone in use changes its offset
    # at any other minute) and tests every minute of a quarter whose hour and day
    # match.
    class ReferenceCron
      QUARTER = 900
      RANGES = [0..59, 0..23, 1..31, 1..12, 0..7].freeze

      @quarters = Hash.new { |zones, zone| zones[zone] = {} }

      # [min, hour, day, month, weekday] on the zone's clock when the quarter starts.
      def self.local(zone, epoch)
        @quarters[zone][epoch] ||= begin
          t = zone.utc_to_local(::Time.at(epoch).utc)
          [t.min, t.hour, t.day, t.month, t.wday].freeze
        end
      end

      def initialize(expression)
        fields = expression.split
        @min, @hour, @dom, @mon, dow = fields.zip(RANGES).map { |field, range| values(field, range) }
        @dow = dow.map { |day| day % 7 }
        @every_dom = fields[2] == '*'
        @every_dow = fields[4] == '*'
      end

      # First match strictly after `epoch` and no later than `within` seconds on.
      def next_after(epoch, zone, within:)
        first = epoch - (epoch % 60) + 60
        (first - (first % QUARTER)).step(epoch + within, QUARTER) do |quarter|
          min, *hour_and_day = self.class.local(zone, quarter)
          next unless open?(*hour_and_day)

          hit = (0...15).find { |i| quarter + (i * 60) >= first && @min.include?(min + i) }
          return quarter + (hit * 60) if hit
        end
        nil
      end

      private

      def open?(hour, dom, mon, dow)
        return false unless @hour.include?(hour) && @mon.include?(mon)
        return @dom.include?(dom) || @dow.include?(dow) unless @every_dom || @every_dow

        (@every_dom || @dom.include?(dom)) && (@every_dow || @dow.include?(dow))
      end

      def values(field, range)
        field.split(',').flat_map do |chunk|
          base, step = chunk.split('/')
          low, high = base == '*' ? range.minmax : base.split('-').map(&:to_i)
          high ||= step ? range.max : low
          (low..high).step((step || 1).to_i).to_a
        end
      end
    end
  end
end

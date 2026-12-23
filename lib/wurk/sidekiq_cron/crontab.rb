# frozen_string_literal: true

module Wurk
  module SidekiqCron
    # {Cron::Parser} plus the two day forms fugit documents, which a schedule file
    # written for the gem may hold: days counted from the end of the month (`L`,
    # `last`, `-2`, `-7-L`) and the nth or last weekday of it (`1#1`, `5#-1`,
    # `5#last`). `config.periodic` keeps the plain five fields of Ent's crontab.
    class Crontab < Cron::Parser
      # `L`, `last` or `-3`.
      FROM_END = /l(?:ast)?|-\d{1,2}/
      DAY_FROM_END = /\A(#{FROM_END})\z/
      DAYS_TO_END = /\A(-?\d{1,2})-(#{FROM_END})\z/
      NTH_WEEKDAY = /\A([0-7])#(-?[1-5]|l(?:ast)?)\z/

      private

      def parse_chunk(chunk, index)
        case index
        when DAY_OF_MONTH then days_from_end(chunk) || super
        when DAY_OF_WEEK then nth_weekday(chunk) || super
        else super
        end
      end

      # Negative days count back from the last one, -1. `10-L` is the plain 10-31.
      def days_from_end(chunk)
        return [day_from_end(::Regexp.last_match(1))] if DAY_FROM_END.match(chunk)
        return unless DAYS_TO_END.match(chunk)

        first, last = ::Regexp.last_match.captures
        return (day_from_end(first)..day_from_end(last)).to_a if first.start_with?('-')

        (parse_value(first, *FIELDS[DAY_OF_MONTH])..31).to_a if last.start_with?('l')
      end

      def day_from_end(text)
        return -1 if text.start_with?('l')

        day = text.to_i
        return day if day.between?(-31, -1)

        raise ArgumentError, "day #{day} is not within a month's last 31"
      end

      # `[weekday, nth]`, nth counting back from the end of the month when negative.
      def nth_weekday(chunk)
        return unless NTH_WEEKDAY.match(chunk)

        day, nth = ::Regexp.last_match.captures
        [[day.to_i % 7, nth.start_with?('l') ? -1 : nth.to_i]]
      end

      # The parser's reading plus the length of its month, which both forms need.
      def clock_reading(time) = super << ::Date.new(time.year, time.mon, -1).day

      def match_month_day?(components)
        super || @fields[DAY_OF_MONTH].include?(components[2] - components[5] - 1)
      end

      def match_weekday?(components)
        return true if super

        day = components[2]
        from_start = ((day - 1) / 7) + 1
        from_end = ((day - components[5]) / 7.0).ceil - 1
        [from_start, from_end].any? { |nth| @fields[DAY_OF_WEEK].include?([components[4], nth]) }
      end
    end
  end
end

# frozen_string_literal: true

module Wurk
  module Cron
    # How {Parser#next_fire_at} walks forward: from an instant that does not
    # match to the next one worth testing, over whole months, days and hours that
    # cannot match. The parser supplies `@fields`, `wall_clock`, `open_day?` and
    # `open_hour?`.
    module ScheduleSearch
      # How far a jump may go without passing a match: to the 27th, which every
      # month has, and to 21:00, further from midnight than any clock change
      # moves the clock.
      LAST_SAFE_DAY = 27
      LAST_SAFE_MINUTE = 21 * 60

      private

      # The next instant after `epoch`, whose clock reads `clock`, with its own
      # reading. An hour or minute step has to land where the clock says it will,
      # or a zone change fell inside it and only the next minute is safe.
      def advance(epoch, clock, zone)
        seconds = closed_seconds(clock)
        return read(epoch + seconds, zone) if seconds.positive?

        minutes = closed_minutes(clock)
        landed = read(epoch + (minutes * 60), zone)
        landed_as_read?(clock, minutes, landed.last) ? landed : read(epoch + 60, zone)
      end

      def read(epoch, zone) = [epoch, wall_clock(epoch, zone)]

      def landed_as_read?(clock, minutes, landed)
        hours, minute = (clock[0] + minutes).divmod(60)
        landed[0] == minute && landed[1] == (clock[1] + hours) % 24
      end

      # Seconds that stay inside a month or a day that cannot match; 0 near its
      # end, or when it can.
      def closed_seconds(clock)
        return (LAST_SAFE_DAY - clock[2]) * 86_400 if clock[2] < LAST_SAFE_DAY && !@fields[3].include?(clock[3])

        minute_of_day = (clock[1] * 60) + clock[0]
        return 0 if minute_of_day >= LAST_SAFE_MINUTE || open_day?(clock)

        (LAST_SAFE_MINUTE - minute_of_day) * 60
      end

      # Minutes to the next one that can match in an open hour, else to the next
      # hour.
      def closed_minutes(clock)
        minute = clock[0]
        following = @fields[0].select { |value| value > minute }.min if open_hour?(clock)
        (following || 60) - minute
      end
    end
  end
end

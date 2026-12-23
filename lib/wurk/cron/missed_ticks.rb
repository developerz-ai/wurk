# frozen_string_literal: true

module Wurk
  module Cron
    # What {Poller} does with an occurrence it reaches late: which one still
    # fires, and one log line and count for those that do not.
    module MissedTicks
      private

      def slot_to_fire(loop_obj, slot, now)
        now - slot > missed_threshold ? latest_due(loop_obj, now) : slot
      end

      # The newest occurrence still inside the window a late slot may fire in.
      def latest_due(loop_obj, now)
        latest = nil
        occurrence = loop_obj.next_fire_at(now - missed_threshold - 1)
        while occurrence && occurrence <= now
          latest = occurrence
          occurrence = loop_obj.next_fire_at(occurrence)
        end
        latest
      end

      # Never tighter than a tick and a half: a raised tick interval must not
      # turn every on-time fire into a "missed" one.
      def missed_threshold
        [@config[:cron_grace] || MISSED_TICK_THRESHOLD, @tick_interval * 1.5].max
      end

      # The first occurrence this tick's claim passes over without firing it, or
      # nil: the stale slot itself, or one that came due after the slot that fires.
      # Two are at least a minute apart, so a tick on time looks nothing up.
      def first_missed(loop_obj, slot, now, firing)
        return slot unless firing == slot
        return if now - slot < 60

        following = loop_obj.next_fire_after(slot)
        following if following && following <= now
      end

      # One line however many occurrences the marks just advanced past, so it
      # carries the count: an every-minute loop three minutes late drops three.
      def skip_missed(loop_obj, expected, now, firing = nil)
        Metrics::Cron.missed(scheduler: Metrics::Cron::PERIODIC)
        logger.warn(
          "[cron] missed tick lid=#{loop_obj.lid} klass=#{loop_obj.klass} " \
          "expected_at=#{expected} now=#{now} drift=#{now - expected}s " \
          "skipped=#{loop_obj.skipped_fires(expected, now, firing)} — skipped, not backfilled"
        )
        nil
      end
    end
  end
end

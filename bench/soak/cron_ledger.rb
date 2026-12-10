# frozen_string_literal: true

module WurkSoak
  # The production poller still owns the claim and enqueue. Capture the exact
  # selected slot for the one every-minute loop registered by the soak.
  module CronPollerLedger
    def enqueue_if_due(loop_obj, marks = nil)
      return super unless soak_cron?(loop_obj)

      Wurk::Context.with(soak_cron_slot: nil) { super }
    end

    private

    def slot_to_fire(loop_obj, slot, now)
      firing = super
      Wurk::Context.add(:soak_cron_slot, firing) if soak_cron?(loop_obj)
      firing
    end

    def enqueue_claimed!(loop_obj)
      jid = super
      return jid unless soak_cron?(loop_obj)

      slot = Wurk::Context.current.fetch(:soak_cron_slot)
      if jid
        Ledger.record('push', jid, 'cron')
        Ledger.record('cron_accept', jid, 'cron', slot)
      else
        Ledger.record('cron_skip', '-', 'cron', slot)
      end
      jid
    end

    def skip_missed(loop_obj, expected, now, firing = nil)
      result = super
      if soak_cron?(loop_obj)
        expected.step(now, CronSlots::EVERY_MINUTE) do |slot|
          Ledger.record('cron_skip', '-', 'cron', slot) unless slot == firing
        end
      end
      result
    end

    def soak_cron?(loop_obj) = WurkSoak.ledger? && loop_obj.klass == 'WurkSoak::CronJob'
  end

  module CronJobSlot
    def job_item
      item = super
      slot = Wurk::Context.current[:soak_cron_slot]
      return item unless slot && klass == 'WurkSoak::CronJob'

      item.merge('args' => item.fetch('args') + [slot])
    end
  end
end

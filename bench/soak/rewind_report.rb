# frozen_string_literal: true

require 'json'
require 'digest'

module WurkSoak
  # Diagnostics only: the strict loss/batch verdict is never overwritten here.
  class RewindReport
    def self.inventory_difference(before, after)
      { 'absent_observed_jids' => (before.keys - after.keys).sort,
        'restored_only_jids' => (after.keys - before.keys).sort,
        'changed_payload_versions' => changed_payload_versions(before, after) }
    end

    def self.changed_payload_versions(before, after)
      (before.keys & after.keys).sort.each_with_object({}) do |jid, changes|
        prior = before.fetch(jid).map { |entry| entry.fetch('payload_sha256') }.uniq
        restored = after.fetch(jid).map { |entry| entry.fetch('payload_sha256') }.uniq
        missing = (prior - restored).sort
        restored_only = (restored - prior).sort
        next if missing.empty? && restored_only.empty?

        changes[jid] = { 'missing' => missing, 'restored_only' => restored_only }
      end
    end

    def initialize(receipts:, book:, kinds:, verdict:)
      @receipts = receipts
      @book = book
      @kinds = kinds
      @verdict = verdict
    end

    def to_h
      observed = {}
      restored_only = []
      changed_versions = {}
      @receipts.each do |receipt|
        verify_receipt(receipt)
        before = receipt.fetch('before').fetch('entries')
        after = receipt.fetch('restored').fetch('entries')
        (before.keys - after.keys).each { |jid| (observed[jid] ||= []).concat(before.fetch(jid)) }
        restored_only.concat(after.keys - before.keys)
        self.class.changed_payload_versions(before, after).each do |jid, change|
          changed_versions[jid] = changed_versions.fetch(jid, {}).merge(change) do |_direction, known, hashes|
            (known | hashes).sort
          end
        end
      end
      completed = observed.keys.select { |jid| @book.dones.key?(jid) }.sort
      handoffs = observed.keys.select { |jid| valid_handoff?(jid) }.sort
      owned = observed.select { |jid, owners| eligible?(jid, owners) }.keys
      pending = (owned & @verdict.fetch(:lost)) - completed - handoffs
      { pending_absent_jids: pending.sort, completed_absent_jids: completed,
        handed_off_absent_jids: handoffs, unproven_lost_jids: (@verdict.fetch(:lost) - pending).sort,
        reintroduced_completed_jids: (restored_only & @book.dones.keys).uniq.sort,
        observed_absent_ownership: observed.sort.to_h, changed_payload_versions: changed_versions.sort.to_h,
        receipts: @receipts.size,
        strict_verdict_preserved: true }
    end

    private

    def verify_receipt(receipt)
      artifact = receipt.fetch('artifact')
      unless Digest::SHA256.file(artifact.fetch('path')).hexdigest == artifact.fetch('sha256') &&
             JSON.parse(File.read(artifact.fetch('path'))) == receipt.except('artifact')
        raise ArgumentError, 'rewind receipt provenance changed'
      end
    end

    def eligible?(jid, owners)
      event = @book.pushes[jid]
      event && owners.all? do |owner|
        owner.fetch('pttl') == -1 && owner.fetch('storage') != 'dead' &&
          @kinds[owner.fetch('class')] == event.kind
      end
    end

    def valid_handoff?(jid)
      !@verdict.fetch(:rescheduled).fetch(:invalid).include?(jid) &&
        @book.handoffs.fetch(jid, {}).keys.any? { |target| @book.pushes.key?(target) }
    end
  end
end

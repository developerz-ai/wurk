# frozen_string_literal: true

module WurkSoak
  module Leadership
    # Actual CAS presence instants bound possible absence. Sparse points cannot
    # establish continuous absence, even during an intentionally long partition.
    class Verdict
      LIMIT = 35.0

      def initialize(events:, window:, route:, clock:)
        @events = events
        @events_by_kind = events.group_by { |event| event['kind'] }
        @matching_indexes = {}
        @supervisors = events_for('supervisor_registered').group_by do |row|
          row['supervisor']&.values_at('pid', 'birth') if row['supervisor'].is_a?(Hash)
        end
        @transitions = events_for('epoch_transition').sort_by { |row| row['t'] }
        @window = window
        @route = route
        @clock = clock
        @issues = []
      end

      def call
        check_writers
        check_epochs
        candidates = @events.select { |event| campaign?(event) && within?(event) }
        positives = candidates.select { |event| authoritative?(event) }.sort_by { |event| event.fetch('t0') }
        @issues << 'unverified_success_receipt' unless positives.size == candidates.size
        gaps = potential_gaps(positives)
        upper = gaps.map { |gap| gap.fetch(:upper_seconds) }.max
        status = @issues.empty? && !positives.empty? && upper < LIMIT ? 'pass' : 'unknown'
        { status: status, limit_seconds: LIMIT, window: @window, positive_receipts: positives.size,
          rejected_success_receipts: candidates.size - positives.size, issues: @issues.uniq,
          max_possible_absence_seconds: upper, potential_gaps: gaps,
          proven_absence_seconds: nil, observed_post_fault_successes: post_fault_successes(positives),
          claim: 'lease absence bound at registered live CAS instants; not continuous consumer progress' }
      end

      private

      def check_writers
        @issues << 'collector_error' unless matching('collector_error').empty?
        exits = @events.select { |row| %w[actor_reaped supervisor_reaped].include?(row['kind']) }
        @issues << 'unverified_process_exit' if exits.any? { |row| row['success'] != true }
        rows = @events.reject { |event| event['kind'] == 'collector_error' }
        rows.group_by { |event| event['writer'] }.each_value { |events| check_writer(events) }
      end

      def check_writer(events)
        first = events.first
        known = first['birth'] && first['clock'].is_a?(String) && events.all? { |row| row['clock'] == @clock }
        @issues << 'unknown_clock_or_lifetime' unless known
        @issues << 'receipt_sequence_gap' unless events.map { |row| row['seq'] } == (1..events.size).to_a
        @issues << 'writer_io_failure' if events.any? { |row| row['failed'] != false }
        @issues << 'missing_writer_checkpoint' unless %w[writer_end writer_checkpoint].include?(events.last['kind'])
      end

      def check_epochs
        return unless @events.any? { |event| event['kind'] == 'epoch_verified' && event['valid'] != true }

        @issues << 'unverified_store_generation'
      end

      def campaign?(event)
        event['kind'] == 'cas' && event['operation'] == 'leader_campaign' && event['result'] == 1
      end

      def within?(event)
        [event['t0'], event['t1']].all? { |value| value.is_a?(Numeric) && value.finite? } &&
          @window.first <= event['t0'] && event['t0'] <= event['t1'] && event['t1'] <= @window.last
      end

      def events_for(kind)
        @events_by_kind.fetch(kind, [])
      end

      def matching(kind, fields = {})
        rows = events_for(kind)
        return rows if fields.empty?

        keys = fields.keys
        index = @matching_indexes[[kind, keys]] ||= rows.group_by { |row| row.slice(*keys) }
        index.fetch(fields, [])
      end

      def authoritative?(event)
        return false unless event['birth'] && event['t'] >= event['t1']

        expected = { 'role' => 'actor', 'route' => @route, 'db' => 1, 'clock' => @clock,
                     'key' => 'dear-leader', 'life_before' => event['birth'], 'life_after' => event['birth'] }
        event.slice(*expected.keys) == expected && actor_valid?(event) && epoch_valid?(event)
      end

      def actor_valid?(event)
        fields = { 'writer' => event['writer'], 'owner' => event['owner'], 'route' => @route }
        hello = matching('actor_hello', fields).find { |row| row['t'] <= event['t0'] }
        return false unless hello

        registration = registration_for(event, hello)
        return false unless registration && registration['t'] <= event['t0']
        return false unless supervisor_valid?(registration)

        closed = matching('writer_end', 'writer' => event['writer']).first
        closed && closed['t'] >= event['t1'] && reaped?(registration, 'actor', closed)
      end

      def reaped?(registration, subject, closed)
        fields = { 'writer' => registration['writer'], 'known' => true, 'success' => true,
                   subject => registration[subject] }
        matching("#{subject}_reaped", fields).any? { |row| row['t'] >= closed['t'] }
      end

      def supervisor_valid?(registration)
        started = @supervisors.fetch(registration.values_at('pid', 'birth'), []).find do |row|
          process = { 'pid' => registration['pid'], 'birth' => registration['birth'], 'parent' => row['pid'] }
          row['role'] == 'coordinator' && row['supervisor'] == process && row['t'] <= registration['t']
        end
        return false unless started

        closed = matching('writer_end', 'writer' => registration['writer']).first
        closed && reaped?(started, 'supervisor', closed)
      end

      def registration_for(event, hello)
        actor = { 'pid' => event['pid'], 'birth' => event['birth'], 'owner' => event['owner'],
                  'route' => @route, 'parent' => hello['parent'], 'parent_birth' => hello['parent_birth'] }
        matching('actor_registered', 'role' => 'supervisor', 'actor' => actor).find do |row|
          row['pid'] == actor['parent'] && row['birth'] == actor['parent_birth']
        end
      end

      def epoch_valid?(event)
        epoch = event['epoch_before']
        return false unless epoch && epoch == event['epoch_after']

        ready = matching('epoch_ready', 'epoch' => epoch, 'route' => @route, 'role' => 'coordinator').find do |row|
          row['t'] <= event['t0']
        end
        return false unless ready

        transition = @transitions.bsearch { |row| row['t'] >= ready['t'] }
        return false if transition && transition['t'] < event['t1']

        fields = { 'writer' => ready['writer'], 'epoch' => epoch, 'valid' => true }
        matching('epoch_verified', fields).any? { |row| row['t'] >= event['t1'] }
      end

      def potential_gaps(points)
        return [{ from: @window.first, to: @window.last, upper_seconds: @window.last - @window.first }] if points.empty?

        gaps = [{ from: @window.first, to: points.first['t1'], upper_seconds: points.first['t1'] - @window.first }]
        points.each_cons(2) do |left, right|
          gaps << { from: left['t0'], to: right['t1'], upper_seconds: right['t1'] - left['t0'] }
        end
        gaps << { from: points.last['t0'], to: @window.last, upper_seconds: @window.last - points.last['t0'] }
      end

      def post_fault_successes(points)
        @events.filter_map do |event|
          next unless event['kind'] == 'partition_cleared'

          first = points.bsearch { |point| point['t0'] >= event['t1'] }
          { cleared: [event['t0'], event['t1']], observed: !first.nil?,
            upper_seconds: first ? first['t1'] - event['t0'] : nil,
            claim: 'first admitted success after clear; not proof of actual recovery transition' }
        end
      end
    end
  end
end

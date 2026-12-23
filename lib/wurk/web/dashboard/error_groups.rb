# frozen_string_literal: true

require 'digest'
require_relative '../job_fields'

module Wurk
  class Web
    module Dashboard
      # Failed jobs as the errors behind them: one group per error class and
      # message, with what varies from job to job in the message masked.
      # Derived from the payloads as they are read; nothing is stored.
      module ErrorGroups
        # How much of a message can name a group, before and after masking.
        MESSAGE_READ = 500
        MESSAGE_SHOWN = 200

        EMAIL = /[\w.+-]+@[\w-]+(?:\.[\w-]+)+/
        # An object's address, a UUID, a digest, a prefixed id (`req_8Hk2LmQ9`,
        # `cus_NffrFeUfNVHib`), and anything that keeps switching between
        # letters and digits. Always a whole run of letters, digits, `_` and
        # `-`, so no part of an id is left over.
        ID = /
          (?<![\w-])
          (?:
            0x\h+ |
            \h+(?:-\h+){4} |
            (?=[a-fA-F]*\d)(?=\d*[a-fA-F])\h{8,} |
            [a-z]{2,8}_(?=[a-z]*[A-Z\d])(?=[A-Z]*[a-z\d])[A-Za-z\d]{8,} |
            (?=[\d_-]*[A-Za-z])\d*(?:[A-Za-z_-]+\d+){3,}[\w-]*
          )
          (?![\w-])
        /x
        NUMBER = /\d+/

        Fingerprint = Data.define(:id, :error_class, :message)

        # Names the group of an error. Keeps what it worked out, because a set
        # that is worth grouping repeats its messages.
        class Fingerprints
          def initialize
            @by_error = ::Hash.new { |all, error_class| all[error_class] = {} }
            @by_name = {}
          end

          def of(error_class, message)
            @by_error[error_class][message] ||= begin
              name = "#{error_class.to_s.scrub.gsub(/0x\h+/, '<id>')}\n#{mask(message.to_s)}"
              @by_name[name] ||= fingerprint(name)
            end
          end

          def of_job(record) = of(record['error_class'], record['error_message'])

          private

          def fingerprint(name)
            error_class, message = name.split("\n", 2)
            Fingerprint.new(id: ::Digest::SHA256.hexdigest(name)[0, 16], error_class: error_class, message: message)
          end

          def mask(message)
            line = message[0, MESSAGE_READ].scrub[/\A[^\r\n]*/]
            line = line.gsub(EMAIL, '<email>') if line.include?('@')
            line.gsub(ID, '<id>').gsub(NUMBER, 'N')[0, MESSAGE_SHOWN]
          end
        end

        # The groups of the jobs added to it. Every group is counted, which a
        # JobScan bounds, and only then are the largest picked: which errors are
        # frequent is not known before the last job.
        class Tally
          # A set of one-off messages would otherwise answer with one group per
          # job. Jobs of the groups left out are counted in #folded.
          CAP = 500

          def initialize(cap: CAP)
            @cap = cap
            @fingerprints = Fingerprints.new
            @groups = {}
            @jobs = 0
          end

          def add(record)
            error = @fingerprints.of_job(record)
            group = @groups[error.id] || start(error)
            @jobs += 1
            group[:count] += 1
            group[:classes][JobFields.text { record.display_class }.to_s] += 1
            see(group, record)
          end

          # The CAP largest, most frequent first.
          def to_a
            largest.map do |group|
              classes = group[:classes].sort_by { |_, count| -count }
              group.merge(classes: classes.map { |klass, count| { klass: klass, count: count } })
            end
          end

          def folded = @jobs - largest.sum { |group| group[:count] }

          private

          def largest = @groups.values.max_by(@cap) { |group| group[:count] }

          def start(error)
            @groups[error.id] = { id: error.id, error_class: error.error_class, message: error.message,
                                  count: 0, first_at: nil, last_at: nil, classes: ::Hash.new(0) }
          end

          def see(group, record)
            first = JobFields.epoch { record.failed_at }
            last = JobFields.epoch { record.retried_at } || first
            group[:first_at] = [group[:first_at], first].compact.min
            group[:last_at] = [group[:last_at], last].compact.max
          end
        end
      end
    end
  end
end

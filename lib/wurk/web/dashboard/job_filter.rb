# frozen_string_literal: true

require_relative '../../redact'
require_relative '../job_fields'
require_relative 'error_groups'

module Wurk
  class Web
    module Dashboard
      # Which jobs a narrowed listing or sweep keeps. A filter answers one
      # message, `pick(raw) { record }`: the job when it matches, else nil. The
      # block builds the job from its payload and runs only when the payload
      # alone cannot settle it, since parsing is most of what a walk costs.
      module JobFilter
        # `?substr=`: a case-insensitive match on what a row shows, which is its
        # class, jid, error class, error message and args as JSON.
        class Substring
          # Characters that separate JSON values, are written escaped, or (`#`)
          # join a mailer to its method when shown: a needle holding one can
          # match the shown text without occurring in the payload.
          RESPELLED = /["\\\[\]{},#[:cntrl:]]/
          # Could be part of a float, which has more than one spelling (1e3).
          FLOATISH = /\A[\d.e+-]*[.e][\d.e+-]*\z/
          # Shown text no payload holds: an absent mailer param, and
          # Encryption's mask.
          SYNTHETIC = ['null', '[encrypted data]'].freeze
          # Escapes that can stand for a character of any needle.
          ESCAPED = %r{\\[u/]}

          def initialize(substr)
            @needle = substr.downcase
            # A `redact_args` hook can show anything at all.
            @raw_decides = ::Wurk::Redact.hook.nil? && !@needle.match?(RESPELLED) && !@needle.start_with?(':') &&
                           !@needle.match?(FLOATISH) && SYNTHETIC.none? { |text| text.include?(@needle) }
          end

          def pick(raw)
            return if @raw_decides && absent?(raw)

            record = yield
            record if match?(record)
          end

          private

          # Not a /…/i pattern: on a payload that keeps almost matching, one
          # takes the needle's length times the payload's.
          def absent?(raw)
            !raw.match?(ESCAPED) && !raw.downcase.include?(@needle)
          rescue ::ArgumentError, ::EncodingError
            false # not UTF-8: let the record's own handling of it decide
          end

          # The args as the SPA shows them: JSON, so `"a@b.c"` or `42]` match as
          # typed.
          def match?(record)
            hit? { record.display_class } || hit? { record.jid } || hit? { record['error_class'] } ||
              hit? { record['error_message'] } || hit? { record.display_args&.then { |args| ::Wurk.dump_json(args) } }
          end

          # A field that cannot be read shows no text to match.
          def hit?(&value) = JobFields.read { value.call.to_s.downcase.include?(@needle) }
        end

        # `?group=`: the jobs of one error group (ErrorGroups), by its id.
        class Group
          ID = /\A[0-9a-f]{16}\z/

          # `within`: another filter the job has to match as well.
          def initialize(group, within: nil)
            @group = group
            @within = within
            @fingerprints = ErrorGroups::Fingerprints.new
          end

          def pick(raw, &)
            record = @within ? @within.pick(raw, &) : yield
            record if record && @fingerprints.of_job(record).id == @group
          end
        end
      end
    end
  end
end

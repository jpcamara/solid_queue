# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module ScheduledDispatching
        # With SolidQueue.dispatch_cursors, the dispatcher seeks past the last
        # job it selected instead of reading through the dead index entries
        # earlier dispatches left. A job can still land behind the position (a
        # late commit, one another dispatcher held, a clock behind), so every
        # dispatch_cursors_full_pass_interval, jittered, and after a full pass
        # that fills its batch, it reads from the start.
        def dispatch_scheduled(batch_size)
          return super unless SolidQueue.dispatch_cursors

          cursor = dispatch_cursor
          full_pass = cursor.full_pass_due?

          ScheduledExecution.dispatch_due(batch_size, after: (cursor.position unless full_pass)) do |selected, last|
            cursor.advance(last) if last
            cursor.full_pass_done if full_pass && selected < batch_size
          end
        end

        def reset_dispatch_cursors!
          @dispatch_cursors = nil
        end

        def expire_dispatch_full_passes!
          @dispatch_cursors&.each_value(&:expire_full_pass)
        end

        private
          def dispatch_cursor
            if @dispatch_cursors_pid != ::Process.pid
              @dispatch_cursors_pid = ::Process.pid
              @dispatch_cursors = nil
            end

            (@dispatch_cursors ||= Concurrent::Map.new).compute_if_absent(ScheduledExecution.connection_pool) { DispatchCursor.new }
          end

          class DispatchCursor
            JITTER = 0.25

            def initialize
              @mutex = Mutex.new
              @position = nil
              @next_full_pass_at = nil
            end

            def position
              @mutex.synchronize { @position }
            end

            def full_pass_due?
              @mutex.synchronize { @next_full_pass_at.nil? || now >= @next_full_pass_at }
            end

            def advance(position)
              @mutex.synchronize { @position = position if @position.nil? || (position <=> @position) > 0 }
            end

            def expire_full_pass
              @mutex.synchronize { @next_full_pass_at = nil }
            end

            def full_pass_done
              interval = SolidQueue.dispatch_cursors_full_pass_interval
              @mutex.synchronize { @next_full_pass_at = now + interval - rand * JITTER * interval }
            end

            private
              def now
                ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              end
          end
      end
    end
  end
end

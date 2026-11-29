# frozen_string_literal: true

module SolidQueue
  # Finishes the jobs a worker has run successfully, in groups, so its
  # threads go on to their next job. Each group is one transaction; if it
  # fails, its executions are finished one by one. A job keeps its claim
  # until its group commits.
  class Finisher
    include AppExecutor

    def initialize(size, on_unrecoverable_error: nil)
      # Threads wait here once as many executions wait as the pool has threads
      @queue = Thread::SizedQueue.new(size)
      @on_unrecoverable_error = on_unrecoverable_error
    end

    def start
      @thread = create_thread { finish_in_groups }
    end

    def finish(execution)
      queue.push(execution)
    rescue ClosedQueueError
      finish_alone(execution)
    end

    # Finishes the executions waiting before returning
    def stop(timeout)
      queue.close
      thread&.join(timeout)
    end

    private
      attr_reader :queue, :thread, :on_unrecoverable_error

      def name
        "solid_queue-finisher-#{object_id}"
      end

      def finish_in_groups
        while execution = queue.pop
          executions = [ execution ]
          executions << queue.pop until queue.empty?

          finish_group(executions)
        end
      end

      def finish_group(executions)
        finished = wrap_in_app_executor { finish_together(executions) }
        executions.each { |execution| finish_alone(execution) } unless finished
      end

      # Returns whether it could
      def finish_together(executions)
        # Alone, which may not need a transaction
        if executions.one? then adapter.finish(executions.first)
        else adapter.finish_all(executions)
        end
        true
      rescue
        false
      end

      def adapter
        ClaimedExecution.database_adapter
      end

      # As a worker's thread does without a finisher
      def finish_alone(execution)
        wrap_in_app_executor { execution.finish }
      rescue Exception => error
        handle_thread_error(error)
        on_unrecoverable_error&.call if error.is_a?(Processes::UnrecoverableError)
      end
  end
end

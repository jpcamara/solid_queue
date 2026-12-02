# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Base
      # The block claims up to limit ready executions from the list's queues.
      # Returns the claimed executions.
      def claim(queue_list, process_id, limit)
        yield
      end

      # The block finishes the job and deletes its claim, unless the claim is
      # already gone. Returns whether it was there.
      def finish(claimed_execution)
        yield
      end

      # The block creates the job's execution, or finds the one it has
      def create_execution(execution_class, job)
        yield
      end
    end
  end
end

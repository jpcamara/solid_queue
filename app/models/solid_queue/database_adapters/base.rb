# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Base
      # The block claims up to limit of the relation's ready executions.
      # Returns the claimed executions.
      def claim(queue_relation, process_id, limit)
        yield
      end

      # The block finishes the job and deletes its claim, unless the claim is
      # already gone. Returns whether it was there.
      def finish(claimed_execution)
        yield
      end

      # Finishes each as finish does, in one transaction
      def finish_all(claimed_executions)
        ClaimedExecution.transaction { claimed_executions.each { |claimed_execution| finish(claimed_execution) } }
      end
    end
  end
end

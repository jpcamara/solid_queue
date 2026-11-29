# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Base
      # Returns the claimed executions
      def claim(queue_relation, process_id, limit)
        ReadyExecution.claim_in_transaction(queue_relation, process_id, limit)
      end

      # Finishes the job and deletes its claim, unless the claim is already gone.
      # Returns whether it was there.
      def finish(claimed_execution)
        claimed_execution.finalize_claim { claimed_execution.job.finished! }
      end

      # Finishes the claims as finish does each, all in one transaction
      def finish_all(claimed_executions)
        ClaimedExecution.transaction { claimed_executions.each { |claimed_execution| finish(claimed_execution) } }
      end
    end
  end
end

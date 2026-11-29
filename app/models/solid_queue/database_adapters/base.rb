# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Base
      # Inserts the row of a job being created with the INSERT Active Record
      # built for it, given as the block, and returns what that returns. Its
      # callbacks then make the job ready, blocked or scheduled.
      def insert_job(job, *)
        yield
      end

      # Inserts the jobs of a perform_all_later and makes each ready, blocked
      # or scheduled, in the transaction it's called in. Returns the jobs
      # enqueued.
      def enqueue_all(active_jobs)
        Job.create_all_and_prepare_for_execution(active_jobs)
      end

      # Returns the claimed executions
      def claim(queue_relation, process_id, limit)
        ReadyExecution.claim_in_transaction(queue_relation, process_id, limit)
      end

      # Finishes the job and deletes its claim, unless the claim is already gone.
      # Returns whether it was there.
      def finish(claimed_execution)
        claimed_execution.finalize_claim { claimed_execution.job.finished! }
      end
    end
  end
end

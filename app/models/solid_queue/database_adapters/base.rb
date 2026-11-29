# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Base
      # Runs the INSERT Active Record built, given as the block
      def insert_job(job, *)
        yield
      end

      # Returns the jobs enqueued
      def enqueue_all(active_jobs)
        Job.create_all_and_prepare_for_execution(active_jobs)
      end

      # Makes the blocked job ready if it gets a concurrency slot
      def release(blocked_execution)
        blocked_execution.release_in_steps
      end

      # Gives back the job's slot and releases the next job blocked on its key
      def unblock_next(job)
        job.unblock_next_blocked_job_in_steps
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

# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Base
      # The block runs the INSERT Active Record built
      def insert_job(job, *)
        yield
      end

      # The block creates the jobs and makes each ready, scheduled or blocked.
      # Returns the jobs enqueued.
      def enqueue_all(active_jobs)
        yield
      end

      # Makes the blocked job ready if it gets a concurrency slot
      def release(blocked_execution)
        blocked_execution.release_in_steps
      end

      # Gives back the job's slot and releases the next job blocked on its key
      def unblock_next(job)
        job.unblock_next_blocked_job_in_steps
      end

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
    end
  end
end

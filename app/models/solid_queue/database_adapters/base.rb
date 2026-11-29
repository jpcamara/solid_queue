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

      # Makes the jobs ready, running the given block, which does it in the
      # ready executions table. The models call it for one job or for many.
      def make_ready(jobs)
        yield
      end

      # Schedules the jobs, running the given block, which does it in the
      # scheduled executions table. Returns what the block returns.
      def schedule(jobs)
        yield
      end

      # Makes up to batch_size scheduled jobs that are due ready, running the
      # given block, which takes them from the scheduled executions table.
      # Returns how many were dispatched.
      def dispatch_scheduled(batch_size)
        yield
      end

      # Returns the claimed executions
      def claim(queue_list, process_id, limit)
        ReadyExecution.claim_from_each_queue(queue_list, limit) do |queue_relation, remaining|
          ReadyExecution.claim_in_transaction(queue_relation, process_id, remaining)
        end
      end

      # Finishes the job and deletes its claim, unless the claim is already gone.
      # Returns whether it was there.
      def finish(claimed_execution)
        claimed_execution.finalize_claim { claimed_execution.job.finished! }
      end
    end
  end
end

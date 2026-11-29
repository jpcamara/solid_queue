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

      # The block makes them ready in the ready executions table
      def make_ready(jobs)
        yield
      end

      # The block schedules them in the scheduled executions table
      def schedule(jobs)
        yield
      end

      # The block dispatches them from the scheduled executions table and
      # returns how many
      def dispatch_scheduled(batch_size)
        yield
      end

      # Deletes the jobs that finished before finished_before, of class_name
      # if given, batch_size at a time, sleeping sleep_between_batches seconds
      # after each batch, running the given block, which does it from the
      # jobs table.
      def clear_finished(batch_size:, finished_before:, class_name:, sleep_between_batches:)
        yield
      end

      # Deletes the batches that succeeded before finished_before,
      # batch_size at a time, sleeping sleep_between_batches seconds after
      # each batch, running the given block, which does it from the batches
      # table.
      def clear_finished_batches(batch_size:, finished_before:, sleep_between_batches:)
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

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

      # The block makes the blocked job ready if it gets a concurrency slot
      def release(blocked_execution)
        yield
      end

      # The block gives back the job's slot and releases the next job blocked
      # on its key
      def unblock_next(job)
        yield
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

      # The block deletes them from the jobs table
      def clear_finished(batch_size:, finished_before:, class_name:, sleep_between_batches:)
        yield
      end

      # The block deletes them from the batches table
      def clear_finished_batches(batch_size:, finished_before:, sleep_between_batches:)
        yield
      end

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
    end
  end
end

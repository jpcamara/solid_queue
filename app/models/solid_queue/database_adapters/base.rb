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

      # Makes due limited jobs ready, or blocks or discards them, taking their
      # slots. The block does it one job at a time.
      def dispatch_limited(jobs)
        yield jobs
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

      # The block takes a slot for the job. Returns the id of the semaphore it
      # came from, or nil if none was free.
      def take_slot(job)
        yield
      end

      # The block gives the job's slot back. Returns whether it did.
      def give_back_slot(job)
        yield
      end

      # The block returns the keys with a slot free, or no semaphore yet
      def keys_with_free_slots(keys)
        yield
      end

      # The block locks the key until the transaction ends, so callers on it
      # take turns
      def lock_concurrency_key(key)
        yield
      end

      # The block returns whether the key has no slot free and count jobs
      # blocked, and locks the last of them. Given true, it leaves out the
      # check for a free slot.
      def full_with_blocked?(key, count)
        yield
      end

      # The block deletes the expired semaphores. Run by the dispatcher's
      # concurrency maintenance.
      def expire_semaphores(batch_size)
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

      # The block finishes each in one transaction
      def finish_all(claimed_executions)
        yield
      end

      # The block creates the job's execution, or finds the one it has
      def create_execution(execution_class, job)
        yield
      end
    end
  end
end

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

      # Takes a concurrency slot for the job. Returns the id of the semaphore
      # it got the slot from, or nil if none was free.
      def take_slot(job)
        Semaphore::Proxy.new(job).wait
      end

      # Gives the job's concurrency slot back. Returns whether it did.
      def give_back_slot(job)
        Semaphore::Proxy.new(job).signal
      end

      # The concurrency keys among these with a slot free, or with no
      # semaphore yet.
      def keys_with_free_slots(keys)
        semaphores = Semaphore.where(key: keys).pluck(:key, :value).to_h
        (keys - semaphores.keys) | semaphores.select { |_key, value| value > 0 }.keys
      end

      # Run by the dispatcher's concurrency maintenance: deletes the
      # semaphores that have expired, batch_size at a time.
      def expire_semaphores(batch_size)
        Semaphore.expired.in_batches(of: batch_size, &:delete_all)
      end

      # Makes the jobs ready, running the given block, which does it in the
      # ready executions table. The models call it for one job or for many.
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

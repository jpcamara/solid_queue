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

      # Makes due limited jobs ready, or blocks or discards them, taking their
      # slots. The block does it one job at a time.
      def dispatch_limited(jobs)
        yield jobs
      end

      # Makes the blocked job ready if it gets a concurrency slot
      def release(blocked_execution)
        blocked_execution.release_in_steps
      end

      # Gives back the job's slot and releases the next job blocked on its key
      def unblock_next(job)
        job.unblock_next_blocked_job_in_steps
      end

      # Returns the id of the semaphore the slot came from, or nil if none was free
      def take_slot(job)
        Semaphore::Proxy.new(job).wait
      end

      # Returns whether the slot was given back
      def give_back_slot(job)
        Semaphore::Proxy.new(job).signal
      end

      # Those with a slot free, or no semaphore yet
      def keys_with_free_slots(keys)
        semaphores = Semaphore.where(key: keys).pluck(:key, :value).to_h
        (keys - semaphores.keys) | semaphores.select { |_key, value| value > 0 }.keys
      end

      # Until the transaction ends, so callers on the key take turns
      def lock_concurrency_key(key)
        Semaphore.lock.find_by(key: key)
      end

      # Read in one statement, without locking, so both come from one moment
      def full_with_blocked?(key, count)
        full = Semaphore.where(key: key, value: ..0)
        if count.positive?
          count_th = BlockedExecution.where(concurrency_key: key).offset(count - 1).limit(1).select(1)
          full = full.where(count_th.arel.exists)
        end
        full.exists?
      end

      # Run by the dispatcher's concurrency maintenance
      def expire_semaphores(batch_size)
        Semaphore.expired.in_batches(of: batch_size, &:delete_all)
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

      # Finishes each as finish does, in one transaction
      def finish_all(claimed_executions)
        ClaimedExecution.transaction { claimed_executions.each { |claimed_execution| finish(claimed_execution) } }
      end

      def create_execution(execution_class, job)
        execution_class.create_or_find_by!(job: job)
      end
    end
  end
end

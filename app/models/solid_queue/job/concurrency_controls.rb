# frozen_string_literal: true

module SolidQueue
  class Job
    module ConcurrencyControls
      extend ActiveSupport::Concern

      # Stored in the job's serialized Active Job data, which Active Job ignores when running the job
      CONCURRENCY_LOCK_KEY = "solid_queue_concurrency_lock"

      included do
        has_one :blocked_execution

        before_destroy :unblock_next_blocked_job, if: -> { concurrency_limited? && ready? }
      end

      class_methods do
        def unblock_next_blocked_jobs(jobs)
          jobs.find_each(&:unblock_next_blocked_job)
        end
      end

      def unblock_next_blocked_job
        self.class.database_adapter.unblock_next(self) do
          if release_concurrency_lock
            release_next_blocked_job
          end
        end
      end

      def release_next_blocked_job
        BlockedExecution.release_one(concurrency_key)
      end

      def acquire_concurrency_lock
        return true unless concurrency_limited?

        if job_class.nil?
          # A job whose class doesn't load skips its limits. Record that it holds no slot,
          # so it doesn't give one back if it runs somewhere its class does load.
          record_concurrency_lock(semaphore_id: nil)
        elsif semaphore_id = Semaphore.wait(self)
          record_concurrency_lock(semaphore_id:, limit: concurrency_limit)
        end
      end

      def concurrency_limited?
        concurrency_key.present?
      end

      # A job that kept its concurrency key after its class dropped limits_concurrency gets a limit of 1
      def concurrency_limit
        job_class.concurrency_limit || 1 if concurrency_limited?
      end

      def concurrency_duration
        job_class ? job_class.concurrency_duration : SolidQueue.default_concurrency_control_period
      end

      # nil for no cap
      def concurrency_max_blocked
        job_class&.concurrency_max_blocked
      end

      # The semaphore the job got its concurrency slot from
      def acquired_semaphore_id
        concurrency_lock&.dig("semaphore_id")
      end

      # The concurrency limit the job had when it got its slot
      def acquired_concurrency_limit
        concurrency_lock&.dig("limit")
      end

      def concurrency_on_conflict
        job_class.concurrency_on_conflict.to_s.inquiry
      end

      def blocked?
        blocked_execution.present?
      end

      def discardable_on_enqueue?
        due? && blocked_queue_full?
      end

      def job_class
        @job_class ||= class_name.safe_constantize
      end

      private
        def release_concurrency_lock
          holds_concurrency_slot? && Semaphore.signal(self)
        end

        def holds_concurrency_slot?
          if concurrency_lock_recorded?
            acquired_semaphore_id.present?
          else
            # Jobs dispatched before Solid Queue recorded their semaphore, which need their class to know their limit
            concurrency_limited? && job_class.present?
          end
        end

        def concurrency_lock_recorded?
          arguments.key?(CONCURRENCY_LOCK_KEY)
        end

        def record_concurrency_lock(semaphore_id:, limit: nil)
          arguments[CONCURRENCY_LOCK_KEY] = { "semaphore_id" => semaphore_id, "limit" => limit }
          update_column :arguments, arguments
          true
        end

        def concurrency_lock
          arguments[CONCURRENCY_LOCK_KEY]
        end

        # Checked before taking the key's lock, so enqueues on a busy key don't
        # wait for it only to be discarded.
        def blocked_queue_full?
          discards_before_locking? && concurrency_max_blocked.present? && !concurrency_on_conflict.discard? &&
            self.class.database_adapter.full_with_blocked?(concurrency_key, concurrency_max_blocked) { |slot_checked = false| full_with_blocked?(slot_checked) }
        end

        # PostgreSQL only: the shared lock would also lock gaps in MySQL, and SQLite has no row locks
        def discards_before_locking?
          concurrency_limited? && SolidQueue.use_skip_locked && self.class.respond_to?(:current_transaction) &&
            self.class.with_connection { |connection| connection.adapter_name == "PostgreSQL" }
        end

        # The discarded job counts on the last blocked one to run in its place,
        # once the transaction enqueuing it commits. So it takes a shared lock on
        # that blocked job, which other discarded jobs can hold at the same time
        # and which keeps the blocked job from being released until they commit.
        def full_with_blocked?(slot_checked = false)
          no_slot = Semaphore.where(key: concurrency_key, value: ..0)
          if concurrency_max_blocked.positive?
            last_blocked = BlockedExecution.where(concurrency_key: concurrency_key).ordered.offset(concurrency_max_blocked - 1).limit(1)
            last_blocked = BlockedExecution.where(id: last_blocked.select(:id))
            last_blocked = last_blocked.where(no_slot.arel.exists) unless slot_checked
            last_blocked.lock("FOR SHARE SKIP LOCKED").pick(:id).present?.tap { |full| release_blocked_job_when_unlocked if full }
          else
            no_slot.exists?
          end
        end

        # A job that finishes while the blocked job is locked can't release it,
        # so it's released here if a slot is free by then
        def release_blocked_job_when_unlocked
          key = concurrency_key
          release = -> { BlockedExecution.release_releasable([ key ]) }

          self.class.current_transaction.then do |transaction|
            transaction.after_commit(&release)
            transaction.after_rollback(&release)
          end
        end

        def handle_concurrency_conflict
          if concurrency_on_conflict.discard?
            destroy
          else
            block
          end
        end

        def block
          return self.class.database_adapter.create_execution(BlockedExecution, self) { BlockedExecution.create_or_find_by!(job: self) } unless concurrency_max_blocked

          transaction do
            self.class.database_adapter.lock_concurrency_key(concurrency_key) { Semaphore.lock.find_by(key: concurrency_key) }

            if BlockedExecution.where(concurrency_key: concurrency_key).count < concurrency_max_blocked
              self.class.database_adapter.create_execution(BlockedExecution, self) { BlockedExecution.create_or_find_by!(job: self) }
            else
              destroy
            end
          end
        end

        def execution
          super || blocked_execution
        end
    end
  end
end

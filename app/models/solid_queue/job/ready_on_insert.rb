# frozen_string_literal: true

module SolidQueue
  class Job
    # Runs a new job's INSERT through the database adapter, which may make
    # it ready in the same statement. Validations and callbacks run as
    # before.
    module ReadyOnInsert
      extend ActiveSupport::Concern

      # Raised by an adapter that discarded the job instead of inserting it
      class Discarded < StandardError; end

      class_methods do
        # Active Record 7.2 and later pass the connection first
        def _insert_record(*insert)
          job = ActiveSupport::IsolatedExecutionState[:solid_queue_job_being_created]
          return super unless job&.class == self

          database_adapter.insert_job(job, *insert) { super }
        end
      end

      attr_writer :made_ready_on_insert

      def saving_in_own_transaction?
        @saving_in_own_transaction
      end

      def with_transaction_returning_status
        # The adapter also checks for a pinned connection's transaction
        @saving_in_own_transaction = new_record? && !self.class.connection_pool.active_connection?&.transaction_open?
        super
      ensure
        @saving_in_own_transaction = false
      end

      def prepare_for_execution
        super unless @made_ready_on_insert
      end

      private
        # Clears the flag once the create callbacks have run, even on failure
        def _create_record(...)
          state = ActiveSupport::IsolatedExecutionState
          outer, state[:solid_queue_job_being_created] = state[:solid_queue_job_being_created], self
          super
        rescue Discarded
          # As if it had been inserted, and destroyed by dispatching
          @new_record, @previously_new_record, @destroyed = false, true, true
          nil
        ensure
          state[:solid_queue_job_being_created] = outer
          @made_ready_on_insert = false
        end

        def create_batch_execution
          super unless @made_ready_on_insert
        end
    end
  end
end

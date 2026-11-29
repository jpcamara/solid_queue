# frozen_string_literal: true

module SolidQueue
  class ReadyExecution < Execution
    scope :queued_as, ->(queue_name) { where(queue_name: queue_name) }

    assumes_attributes_from_job

    class << self
      def claim(queue_list, limit, process_id)
        database_adapter.claim(queue_list, process_id, limit)
      end

      # Yields each queue's relation from queue_list, in order, with how many
      # are left to claim of limit, given what the block returned for the
      # queues before, and the queue's name, or :all for every queue, and
      # returns all it returned.
      def claim_from_each_queue(queue_list, limit)
        QueueSelector.new(queue_list, self).relations_by_queue.flat_map do |key, queue_relation|
          next [] if limit <= 0

          yield(queue_relation, limit, key).tap do |locked|
            limit -= locked.size
          end
        end
      end

      def aggregated_count_across(queue_list)
        QueueSelector.new(queue_list, self).scoped_relations.map(&:count).sum
      end

      # The claim that works on every database, in one transaction.
      # DatabaseAdapters::Base#claim runs it.
      # with_jobs loads each claim's job with it.
      def claim_in_transaction(queue_relation, process_id, limit, with_jobs: false)
        transaction do
          candidates = select_candidates(queue_relation, limit)
          lock_candidates(candidates, process_id, with_jobs: with_jobs)
        end
      end

      private
        def select_candidates(queue_relation, limit)
          # Force query execution here with #to_a to avoid unintended FOR UPDATE query executions
          queue_relation.ordered.limit(limit).non_blocking_lock.select(:id, :job_id).to_a
        end

        def lock_candidates(executions, process_id, with_jobs:)
          return [] if executions.none?

          SolidQueue::ClaimedExecution.claiming(executions.map(&:job_id), process_id, with_jobs: with_jobs) do |claimed|
            ids_to_delete = executions.index_by(&:job_id).values_at(*claimed.map(&:job_id)).map(&:id)
            where(id: ids_to_delete).delete_all
          end
        end


        def discard_jobs(job_ids)
          Job.unblock_next_blocked_jobs Job.where(id: job_ids)
          super
        end
    end
  end
end

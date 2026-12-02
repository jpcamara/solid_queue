# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module Finishing
        # Deletes the claim and marks the job finished in one statement. A claim
        # already gone leaves the job alone. Only for jobs kept once finished,
        # not in a batch, with nothing else to save; callbacks on the job's
        # update don't run.
        def finish(claimed_execution)
          job = claimed_execution.job
          return super unless SolidQueue.preserve_finished_jobs? && !job.batched? && !job.has_changes_to_save? && finishable_on_connection?

          now = Time.current
          finalized = ClaimedExecution.transaction { delete_claim_and_finish_job(claimed_execution, now) } > 0

          if finalized
            attributes = [ "finished_at", *("updated_at" if Job.record_timestamps) ]
            attributes.each { |attribute| job[attribute] = now }
            job.clear_attribute_changes(attributes)
          end

          finalized
        end

        private
          def delete_claim_and_finish_job(claimed_execution, now)
            ClaimedExecution.with_connection do |connection|
              # select_all doesn't clear the query cache, as a write would
              ActiveRecord::Base.clear_query_caches_for_current_thread if connection.pool.dirties_query_cache

              connection.select_all(finish_sql(Job.record_timestamps),
                "SolidQueue::ClaimedExecution Finish", [ claimed_execution.id, now ], preparable: true).length
            end
          end

          # $1 is the claim id and $2 the finish time
          def finish_sql(with_timestamps)
            (@finish_sql ||= {})[with_timestamps] ||= begin
              claims, jobs = ClaimedExecution.quoted_table_name, Job.quoted_table_name
              set = with_timestamps ? "finished_at = $2, updated_at = $2" : "finished_at = $2"

              <<~SQL.squish.freeze
                WITH claim AS (DELETE FROM #{claims} WHERE id = $1 RETURNING job_id)
                UPDATE #{jobs} SET #{set}
                FROM claim WHERE #{jobs}.id = claim.job_id
                RETURNING #{jobs}.id
              SQL
            end
          end

          # A rollback would leave the job finished in memory. Active Record
          # takes a WITH statement for a read, so it wouldn't block the write.
          def finishable_on_connection?
            ClaimedExecution.with_connection do |connection|
              !connection.preventing_writes? && !connection.transaction_open?
            end
          end
      end
    end
  end
end

# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module Finishing
        # Deletes the claim and marks the job finished in one statement, without
        # BEGIN and COMMIT where it can. A claim already gone leaves the job
        # alone. Only for jobs kept once finished, not in a batch, with nothing
        # else to save; callbacks on the job's update don't run.
        def finish(claimed_execution)
          return super unless finishable_in_one_statement?([ claimed_execution ])

          finish_in_one_statement([ claimed_execution ]).any?
        end

        # In one statement, when each could be finished in one alone
        def finish_all(claimed_executions)
          return super unless finishable_in_one_statement?(claimed_executions)

          finish_in_one_statement(claimed_executions)
        end

        private
          def finishable_in_one_statement?(claimed_executions)
            SolidQueue.preserve_finished_jobs? &&
              claimed_executions.none? { |claimed_execution| claimed_execution.job.batched? || claimed_execution.job.has_changes_to_save? } &&
              ClaimedExecution.with_connection { |connection| finishable_on_connection?(connection) }
          end

          # Returns the claimed executions it finished
          def finish_in_one_statement(claimed_executions)
            now = Time.current
            finished_job_ids = ClaimedExecution.with_connection do |connection|
              with_statement_autocommit(connection, eligible: true) do |autocommit|
                if autocommit
                  delete_claims_and_finish_jobs(connection, claimed_executions, now)
                else
                  ClaimedExecution.transaction { delete_claims_and_finish_jobs(connection, claimed_executions, now) }
                end
              end
            end.to_set

            attributes = [ "finished_at", *("updated_at" if Job.record_timestamps) ]
            claimed_executions.select { |claimed_execution| finished_job_ids.include?(claimed_execution.job_id) }.each do |claimed_execution|
              attributes.each { |attribute| claimed_execution.job[attribute] = now }
              claimed_execution.job.clear_attribute_changes(attributes)
            end
          end

          # Returns the ids of the jobs it finished
          def delete_claims_and_finish_jobs(connection, claimed_executions, now)
            # select_all doesn't clear the query cache, as a write would
            ActiveRecord::Base.clear_query_caches_for_current_thread if connection.pool.dirties_query_cache

            # A single claim keeps its own prepared statement
            sql, ids = if claimed_executions.one?
              [ finish_sql("id = $1", Job.record_timestamps), claimed_executions.first.id ]
            else
              [ finish_sql("id = ANY(CAST($1 AS bigint[]))", Job.record_timestamps), "{#{claimed_executions.map(&:id).join(",")}}" ]
            end

            connection.select_all(sql, "SolidQueue::ClaimedExecution Finish", [ ids, now ], preparable: true).rows.map { |(id)| id.to_i }
          end

          # $1 is the claim ids and $2 the finish time
          def finish_sql(claims_condition, with_timestamps)
            (@finish_sql ||= {})[[ claims_condition, with_timestamps ]] ||= begin
              claims, jobs = ClaimedExecution.quoted_table_name, Job.quoted_table_name
              set = with_timestamps ? "finished_at = $2, updated_at = $2" : "finished_at = $2"

              <<~SQL.squish.freeze
                WITH claim AS (DELETE FROM #{claims} WHERE #{claims_condition} RETURNING job_id)
                UPDATE #{jobs} SET #{set}
                FROM claim WHERE #{jobs}.id = claim.job_id
                RETURNING #{jobs}.id
              SQL
            end
          end

          # A rollback would leave the jobs finished in memory. Active Record
          # takes a WITH statement for a read, so it wouldn't block the write.
          def finishable_on_connection?(connection)
            !connection.preventing_writes? && !connection.transaction_open?
          end
      end
    end
  end
end

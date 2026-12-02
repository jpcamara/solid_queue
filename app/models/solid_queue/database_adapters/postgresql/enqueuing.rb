# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module Enqueuing
        # Inserts a due job with its ready execution in one statement, which
        # also counts it into its batch and takes its concurrency slot, if any.
        #
        # When the statement is the save's only write, it runs without BEGIN and
        # COMMIT: Active Record begins a transaction lazily, so one that nothing
        # else ran in is never begun.
        def insert_job(job, connection, values, returning)
          return super unless insertable_ready?(job, connection)

          returned = insert_ready(job, connection, values, Array(returning))
          raise Batch::AlreadyFinished, "Can't add jobs into an already finished batch" if returned.nil?

          if job.concurrency_limited?
            semaphore_id = returned.pop
            job.arguments[Job::ConcurrencyControls::CONCURRENCY_LOCK_KEY] = { "semaphore_id" => semaphore_id, "limit" => job.concurrency_limit } if semaphore_id
          end

          job.made_ready_on_insert = true
          returned
        end

        private
          def insert_ready(job, connection, values, returning)
            binds = values.map do |name, value|
              value.is_a?(ActiveModel::Attribute) ? value : ActiveRecord::Relation::QueryAttribute.new(name.to_s, value, Job.type_for_attribute(name))
            end
            bind = ->(value, model, attribute) do
              binds << ActiveRecord::Relation::QueryAttribute.new(attribute.to_s, value, model.type_for_attribute(attribute))
              "CAST($#{binds.size} AS #{model.columns_hash[attribute.to_s].sql_type})"
            end
            quote = connection.method(:quote_column_name)

            columns = values.keys.map(&quote)
            inserted = Array.new(binds.size) { |i| "$#{i + 1}" }
            ready_columns = ReadyExecution.assumable_attributes_from_job.map(&quote).join(", ")
            returned = returning.map { |name| "job.#{quote.(name)}" }
            from_job = [ "id", "created_at", *ReadyExecution.assumable_attributes_from_job, *returning ]
            from_job << "batch_id" if job.batched?
            from_job << "concurrency_key" if job.concurrency_limited?
            ctes, inserted_if, ready_if = [], nil, nil

            # Counted first, as BatchExecution.create_all_from_jobs does. Nothing
            # else is written if the batch has finished.
            if job.batched?
              ctes << <<~SQL
                batch AS (
                  UPDATE #{Batch.quoted_table_name} SET total_jobs = total_jobs + #{bind.(BatchExecution.count_new_jobs_among([ job ]), Batch, :total_jobs)}
                  WHERE id = #{bind.(job.batch_id, Batch, :id)} AND finished_at IS NULL
                  RETURNING id
                )
              SQL
              inserted_if = "EXISTS (SELECT 1 FROM batch)"
            end

            # Takes a slot as Semaphore.wait does, and blocks the job without one
            if job.concurrency_limited?
              expires_at, limit = bind.(job.concurrency_duration.from_now, Semaphore, :expires_at), bind.(job.concurrency_limit, Semaphore, :value)
              now = bind.(Time.current, Semaphore, :created_at)

              ctes << <<~SQL
                semaphore AS (
                  INSERT INTO #{Semaphore.quoted_table_name} (key, value, expires_at, created_at, updated_at)
                  SELECT #{bind.(job.concurrency_key, Semaphore, :key)}, #{limit} - 1, #{expires_at}, #{now}, #{now}
                  #{"WHERE #{inserted_if}" if inserted_if}
                  ON CONFLICT (key) DO UPDATE SET value = #{Semaphore.quoted_table_name}.value - 1, expires_at = EXCLUDED.expires_at
                  WHERE #{Semaphore.quoted_table_name}.value > 0
                  RETURNING id
                )
              SQL
              ready_if = "WHERE EXISTS (SELECT 1 FROM semaphore)"

              arguments = values.keys.index { |name| name.to_s == "arguments" }
              lock = "',#{connection.quote_string(Job::ConcurrencyControls::CONCURRENCY_LOCK_KEY.to_json)}:{\"semaphore_id\":' || (SELECT id FROM semaphore) || ',\"limit\":' || #{limit} || '}}'"
              inserted[arguments] = "COALESCE(left(#{inserted[arguments]}, -1) || #{lock}, #{inserted[arguments]})"
              returned << "(SELECT id FROM semaphore)"
            end

            ctes << <<~SQL
              job AS (
                INSERT INTO #{Job.quoted_table_name} (#{columns.join(", ")})
                #{inserted_if ? "SELECT #{inserted.join(", ")} WHERE #{inserted_if}" : "VALUES (#{inserted.join(", ")})"}
                RETURNING #{from_job.map(&:to_s).uniq.map(&quote).join(", ")}
              )
            SQL
            ctes << <<~SQL
              ready AS (
                INSERT INTO #{ReadyExecution.quoted_table_name} (job_id, #{ready_columns}, created_at)
                SELECT id, #{ready_columns}, created_at FROM job #{ready_if}
              )
            SQL
            if job.concurrency_limited?
              ctes << <<~SQL
                blocked AS (
                  INSERT INTO #{BlockedExecution.quoted_table_name} (job_id, queue_name, priority, concurrency_key, expires_at, created_at)
                  SELECT id, queue_name, priority, concurrency_key, #{expires_at}, created_at FROM job WHERE NOT EXISTS (SELECT 1 FROM semaphore)
                )
              SQL
            end
            if job.batched?
              ctes << <<~SQL
                batch_execution AS (
                  INSERT INTO #{BatchExecution.quoted_table_name} (job_id, batch_id, created_at)
                  SELECT id, batch_id, created_at FROM job
                )
              SQL
            end

            sql = "WITH #{ctes.join(", ")} SELECT #{returned.join(", ")} FROM job".squish

            on_its_own = job.saving_in_own_transaction? && connection.open_transactions == 1 &&
              !connection.current_transaction.materialized? && !connection.current_transaction.isolation_level &&
              nothing_written_after_insert?(job) && running_queries_cancellable? && nothing_to_read?(connection)

            # select_all doesn't clear the query cache, as a write would
            ActiveRecord::Base.clear_query_caches_for_current_thread if connection.pool.dirties_query_cache

            completed = false
            begin
              connection.internal_exec_query(sql, "#{Job.name} Create", binds, materialize_transactions: !on_its_own).rows.first.tap { completed = true }
            ensure
              # Interrupted while waiting on a lock, it would still commit once it
              # got it
              connection.send(:cancel_any_running_query) if on_its_own && !completed
            end
          end

          # Active Record takes a WITH statement for a read, so it wouldn't block
          # the write. internal_exec_query is gone on Rails main.
          def insertable_ready?(job, connection)
            !connection.preventing_writes? && connection.use_insert_returning? && connection.respond_to?(:internal_exec_query) &&
              job.due? &&
              (!job.concurrency_limited? || (job.job_class.present? && !job.concurrency_on_conflict.discard? && slot_recordable_in_arguments?(job)))
          end

          # The slot's entry goes before the arguments' first key
          def slot_recordable_in_arguments?(job)
            job.arguments.is_a?(Hash) && job.arguments.any? && !job.arguments.key?(Job::ConcurrencyControls::CONCURRENCY_LOCK_KEY)
          end

          # Callbacks that run after the insert in the save's transaction
          def nothing_written_after_insert?(job)
            callbacks = [ *job.class._save_callbacks, *job.class._create_callbacks ].reject { |callback| callback.kind == :before }
            (callbacks + job.class._before_commit_callbacks.to_a).all? do |callback|
              case callback.filter
              when :prepare_for_execution, :create_batch_execution then true
              when /\Aautosave_associated_records_for_(.+)\z/ then !job.association_cached?($1.to_sym)
              else false
              end
            end
          end

          # A connection the server closed has its closing message waiting. BEGIN
          # would reconnect; a statement on its own can't be retried safely.
          def nothing_to_read?(connection)
            raw = connection.send(:any_raw_connection)
            !IO.select([ raw.socket_io ], nil, nil, 0)
          rescue PG::Error, IOError
            false
          end

          # Active Record can't cancel a query with libpq 18 and pg before 1.6
          def running_queries_cancellable?
            !(PG.library_version >= 18_00_00 && Gem::Version.new(PG::VERSION) < Gem::Version.new("1.6.0"))
          end
      end
    end
  end
end

# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      # Each process remembers, per queue, the (priority, id) of the last
      # ready execution it claimed and seeks past it, instead of reading
      # through the dead index entries claims leave at the start while vacuum
      # is held back.
      #
      # Rows can still appear below the position: a claim that rolled back, a
      # late commit, a row skipped while locked. Two passes find them:
      # * floored, every claim_cursors_discovery_interval: picks from a window
      #   above the floor (the highest id seen before the last full pass) and
      #   claims the picks by id;
      # * full, every claim_cursors_full_discovery_interval, jittered: a claim
      #   from the start, the only pass that reaches below the floor.
      #
      # Within a priority, claims follow id rather than job_id.
      module ClaimCursors
        FLOORED_WINDOW = 500

        class Cursors
          # Jittered earlier, so processes started together spread out
          FULL_DISCOVERY_JITTER = 0.25

          def initialize(clock: -> { ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) })
            @clock = clock
            @mutex = Mutex.new
            @positions = {}
            @floors = {}
            @observed_max_id = nil
            @next_discovery_at = {}
            @next_full_discovery_at = {}
          end

          # Ids are allocated in increasing order; a row that breaks that only
          # waits for the next full pass
          def observe(id)
            @mutex.synchronize do
              @observed_max_id = id if id && (@observed_max_id.nil? || id > @observed_max_id)
            end
          end

          def observed_max_id
            @mutex.synchronize { @observed_max_id }
          end

          def state(key)
            @mutex.synchronize { [ discovery_without_lock(key), @floors[key], @positions[key]&.dup ] }
          end

          def position(key)
            @mutex.synchronize { @positions[key]&.dup }
          end

          def floor(key)
            @mutex.synchronize { @floors[key] }
          end

          def advance(key, position)
            @mutex.synchronize do
              current = @positions[key]
              @positions[key] = position.dup if current.nil? || (current <=> position).negative?
            end
          end

          def discovery_due?(key)
            @mutex.synchronize { due_without_lock?(@next_discovery_at, key) }
          end

          def full_discovery_due?(key)
            @mutex.synchronize { due_without_lock?(@next_full_discovery_at, key) }
          end

          def record_full_discovery(key, position, floor)
            @mutex.synchronize do
              @positions[key] = position&.dup
              @floors[key] = floor
              @next_discovery_at[key] = monotonic_time + SolidQueue.claim_cursors_discovery_interval
              @next_full_discovery_at[key] = monotonic_time + jittered_full_discovery_interval
            end
          end

          # A floored pass may set a missing position but never move one, or
          # rows below its floor would fall behind the position
          def seed(key, position)
            @mutex.synchronize do
              @positions[key] = position.dup if @positions[key].nil?
            end
          end

          def record_floored_discovery(key)
            @mutex.synchronize do
              @next_discovery_at[key] = monotonic_time + SolidQueue.claim_cursors_discovery_interval
            end
          end

          def expire_discovery!(key)
            @mutex.synchronize { @next_discovery_at[key] = monotonic_time }
          end

          def expire_full_discovery!(key)
            @mutex.synchronize do
              @next_discovery_at[key] = monotonic_time
              @next_full_discovery_at[key] = monotonic_time
            end
          end

          def reset!
            @mutex.synchronize do
              @positions.clear
              @floors.clear
              @observed_max_id = nil
              @next_discovery_at.clear
              @next_full_discovery_at.clear
            end
          end

          private
            def discovery_without_lock(key)
              return nil unless due_without_lock?(@next_discovery_at, key)
              return :full if @floors[key].nil? || due_without_lock?(@next_full_discovery_at, key)

              :floored
            end

            def due_without_lock?(deadlines, key)
              deadline = deadlines[key]
              deadline.nil? || monotonic_time >= deadline
            end

            def jittered_full_discovery_interval
              interval = SolidQueue.claim_cursors_full_discovery_interval
              interval - rand * FULL_DISCOVERY_JITTER * interval
            end

            def monotonic_time
              @clock.call
            end
        end

        class << self
          # Ids belong to one table, so there's a set per connection pool. Forked
          # processes start their own.
          def for(pool)
            registry.compute_if_absent(pool) { Cursors.new }
          end

          def reset!
            registry.each_value(&:reset!)
          end

          private
            def registry
              if @pid != ::Process.pid
                @pid = ::Process.pid
                @registry = Concurrent::Map.new
              end

              @registry
            end
        end

        def claim(queue_list, process_id, limit)
          return super unless SolidQueue.claim_cursors

          ReadyExecution.with_connection do |connection|
            return super if connection.preventing_writes?

            ReadyExecution.claim_from_each_queue(queue_list, limit) do |queue_relation, remaining, key|
              claim_with_cursor(connection, key, queue_relation, process_id, remaining).tap do |claimed|
                instrument_claim(process_id, claimed)
              end
            end
          end
        end

        def claim_cursors
          ClaimCursors.for(ReadyExecution.connection_pool)
        end

        private
          def claim_with_cursor(connection, key, queue_relation, process_id, limit)
            discovery, floor, position = claim_cursors.state(key)

            case discovery
            when :full    then claim_discovering(connection, key, queue_relation, process_id, limit)
            when :floored then claim_discovering_above(connection, key, floor, position, queue_relation, process_id, limit)
            else
              position ? claim_along_cursor(connection, key, position, queue_relation, process_id, limit) : []
            end
          end

          # Its floor is the highest id seen before it
          def claim_discovering(connection, key, queue_relation, process_id, limit)
            floor = claim_cursors.observed_max_id
            claimed, positions = claim_positioned(connection, queue_relation.order(:priority, :id).limit(limit), process_id)

            claim_cursors.observe(positions.map(&:last).max)
            claim_cursors.record_full_discovery(key, positions.last, floor)

            claimed
          end

          # One transaction for both claims, so a failed seek doesn't strand the
          # picks. The next floored pass is due at once only when the window had
          # more than the limit below the position; a full window alone wouldn't
          # reach further sooner.
          def claim_discovering_above(connection, key, floor, position, queue_relation, process_id, limit)
            drained = seed = nil

            claimed = ReadyExecution.transaction(requires_new: true) do
              window = queue_relation.where("id > ?", floor).order(:id).limit(FLOORED_WINDOW).pluck(:priority, :id)
              region = position ? window.select { |row| (row <=> position) <= 0 } : window
              picked = region.sort.first(limit)

              below = picked.any? ? claim_positioned(connection, queue_relation.where("id = ANY(CAST($2 AS bigint[]))"), process_id, [ "{#{picked.map(&:last).join(",")}}" ]).first : []
              drained = region.size <= limit
              seed = picked.last unless position

              if position && below.size < limit
                below + claim_along_cursor(connection, key, position, queue_relation, process_id, limit - below.size)
              else
                below
              end
            end

            claim_cursors.seed(key, seed) if seed
            claim_cursors.record_floored_discovery(key) if drained

            claimed
          end

          # An empty seek keeps the position: new rows get higher ids
          def claim_along_cursor(connection, key, position, queue_relation, process_id, limit)
            relation = queue_relation.where("(priority, id) > (CAST($2 AS integer), CAST($3 AS bigint))").order(:priority, :id).limit(limit)
            claimed, positions = claim_positioned(connection, relation, process_id, position)

            if positions.any?
              claim_cursors.observe(positions.map(&:last).max)
              claim_cursors.advance(key, positions.last)
            end

            claimed
          end

          # Values bind from $2. Returns the claims in (priority, id) order and their
          # positions.
          def claim_positioned(connection, relation, process_id, values = [])
            candidates = relation.non_blocking_lock.select(:id, :job_id, :priority).to_sql
            rows = run_claim(connection, "WITH candidates AS (#{candidates}), #{positioned_claim_sql}", [ process_id, *values ])
              .sort_by { |row| [ row["ready_priority"], row["ready_id"] ] }

            positions = rows.map { |row| [ row.delete("ready_priority"), row.delete("ready_id") ] }
            [ rows.map { |row| claim_from(row) }, positions ]
          end

          def run_claim(connection, sql, binds)
            # select_all doesn't clear the query cache, as a write would
            ActiveRecord::Base.clear_query_caches_for_current_thread if connection.pool.dirties_query_cache

            connection.select_all(sql, "SolidQueue::ReadyExecution Claim", binds, preparable: true).to_a
          end

          def claim_from(row)
            claim = ClaimedExecution.instantiate("id" => row.delete("claimed_id"), "job_id" => row["id"],
              "process_id" => row.delete("claimed_process_id"), "created_at" => row.delete("claimed_created_at"))
            claim.association(:job).target = Job.instantiate(row)
            claim
          end

          def instrument_claim(process_id, claimed)
            if claimed.any?
              job_ids = claimed.map(&:job_id)
              SolidQueue.instrument(:claim, process_id: process_id, job_ids: job_ids, size: claimed.size, claimed_job_ids: job_ids)
            end
          end

          def positioned_claim_sql
            @positioned_claim_sql ||= begin
              ready, claims, jobs = ReadyExecution.quoted_table_name, ClaimedExecution.quoted_table_name, Job.quoted_table_name

              <<~SQL.squish.freeze
                claimed AS (
                  INSERT INTO #{claims} (job_id, process_id, created_at)
                  SELECT job_id, CAST($1 AS bigint), CURRENT_TIMESTAMP FROM candidates
                  RETURNING id, job_id, process_id, created_at
                ), deleted AS (
                  DELETE FROM #{ready} USING candidates WHERE #{ready}.id = candidates.id
                )
                SELECT #{jobs}.*, claimed.id AS claimed_id, claimed.process_id AS claimed_process_id,
                  claimed.created_at AS claimed_created_at, candidates.id AS ready_id, candidates.priority AS ready_priority
                FROM claimed JOIN #{jobs} ON #{jobs}.id = claimed.job_id JOIN candidates ON candidates.job_id = claimed.job_id
              SQL
            end
          end
      end
    end
  end
end

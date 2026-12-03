# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql
      module Autocommit
        private
          # Yields whether to run the statement without BEGIN and COMMIT. One
          # interrupted while waiting on a lock would still commit once it got
          # it, so it's cancelled.
          def with_statement_autocommit(connection, eligible:)
            autocommit = eligible && running_queries_cancellable? && nothing_to_read?(connection)
            completed = false
            yield(autocommit).tap { completed = true }
          ensure
            connection.send(:cancel_any_running_query) if autocommit && !completed
          end

          # A connection the server closed has its closing message waiting. BEGIN
          # would reconnect; a statement on its own can't be retried safely.
          def nothing_to_read?(connection)
            raw = connection.send(:any_raw_connection)
            # IO.select would start a thread under a fiber scheduler
            !raw.socket_io.wait_readable(0)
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

# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Mysql
      module Claiming
        # Loads the claims' jobs in the same query
        def claim(queue_relation, process_id, limit)
          ReadyExecution.claim_in_transaction(queue_relation, process_id, limit, with_jobs: true)
        end
      end
    end
  end
end

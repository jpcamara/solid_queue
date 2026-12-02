# frozen_string_literal: true

module SolidQueue
  module DatabaseAdapters
    class Postgresql < Base
      include Claiming, Finishing
      include ClaimCursors
    end
  end
end

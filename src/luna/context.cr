module Luna
  # Transaction state belongs to the current fiber. Fibers can move between
  # execution-context threads, so thread-local storage can leak a transaction
  # into unrelated work or lose it after a yield.
  class ::Fiber
    property luna_context_connection : DB::Connection?
    property luna_context_transaction_depth : Int32 = 0
  end

  class ::Thread
    property luna_context_connection : DB::Connection?
    property luna_context_transaction_depth : Int32 = 0
  end

  module Context
    private def self.current_context : ::Fiber | ::Thread
      {% if compare_versions(Crystal::VERSION, "1.22.0") >= 0 %}
        ::Fiber.current? || ::Thread.current
      {% else %}
        ::Fiber.current
      {% end %}
    end

    def self.with_connection(conn : DB::Connection, &)
      context = current_context
      prev = context.luna_context_connection
      context.luna_context_connection = conn
      begin
        yield
      ensure
        context.luna_context_connection = prev
      end
    end

    def self.current_connection : DB::Connection?
      current_context.luna_context_connection
    end

    def self.transaction_depth : Int32
      current_context.luna_context_transaction_depth
    end

    def self.in_transaction? : Bool
      @@transaction_depth > 0
    end

    def self.with_transaction(&)
      context = current_context
      context.luna_context_transaction_depth += 1
      begin
        yield
      ensure
        context.luna_context_transaction_depth -= 1
      end
    end
  end
end

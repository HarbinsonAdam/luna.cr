require "../spec_helper"

describe Luna::Context do
  it "keeps transaction connections isolated between fibers" do
    first_connection = Channel(UInt64).new
    release_first = Channel(Nil).new
    first_finished = Channel(Nil).new
    second_connection = Channel(UInt64).new

    spawn do
      Luna.transaction do
        connection_id = Luna::Context.current_connection.try(&.object_id) || raise "transaction connection should be available"
        first_connection.send(connection_id)
        release_first.receive
      end
      first_finished.send(nil)
    end

    first_id = first_connection.receive

    spawn do
      Luna.transaction do
        connection_id = Luna::Context.current_connection.try(&.object_id) || raise "transaction connection should be available"
        second_connection.send(connection_id)
      end
    end

    second_id = second_connection.receive
    release_first.send(nil)
    first_finished.receive

    first_id.should_not eq(second_id)
  end

  it "restores transaction context after a nested scope" do
    Luna.transaction do
      Luna::Context.transaction_depth.should eq(1)
      Luna::Context.in_transaction?.should be_true

      Luna.transaction do
        Luna::Context.transaction_depth.should eq(2)
      end

      Luna::Context.transaction_depth.should eq(1)
      Luna::Context.in_transaction?.should be_true
    end

    Luna::Context.current_connection.should be_nil
    Luna::Context.transaction_depth.should eq(0)
    Luna::Context.in_transaction?.should be_false
  end

  it "rejects a nested transaction that requests another connection" do
    expect_raises(ArgumentError, /Cannot nest Luna transaction/) do
      Luna.transaction(:default) do
        Luna.transaction(:reports) { }
      end
    end
  end

  it "runs commit callbacks after commit and rollback callbacks after rollback" do
    events = [] of Symbol

    Luna.transaction do
      Luna.after_commit { events << :committed }
      Luna.after_rollback { events << :rolled_back }
      events.should be_empty
    end
    events.should eq([:committed])

    events.clear
    Luna.transaction do
      Luna.after_commit { events << :committed }
      Luna.after_rollback { events << :rolled_back }
      raise Luna::Rollback.new
    end
    events.should eq([:rolled_back])
  end

  it "runs after_commit immediately and ignores after_rollback outside a transaction" do
    events = [] of Symbol
    Luna.after_commit { events << :committed }
    Luna.after_rollback { events << :rolled_back }
    events.should eq([:committed])
  end

  it "keeps native thread context separate from the current fiber" do
    connection = Luna::Setup.db_connections(:default).checkout
    thread_context_matches = false

    thread = Thread.new do
      Luna::Context.with_connection(connection) do
        thread_context_matches = Luna::Context.current_connection == connection
      end
    end

    thread.join
    connection.release

    thread_context_matches.should be_true
    Luna::Context.current_connection.should be_nil
  end
end

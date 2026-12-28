require "spec"

# Dummy migrations to exercise the registration macro and version parser
module Luna::Migrations::TestMigrations
  # Example: classic timestamp-based migration name
  class V20250101010101_CreateUsers < Luna::BaseMigration
    def change
      # no-op for this unit test
    end
  end

  # Example: name that only contains a long digit sequence
  class CreatePosts20250102020202 < Luna::BaseMigration
    def change
      # no-op for this unit test
    end
  end

  # Example: missing version in the class name to trigger an error
  class CreateComments < Luna::BaseMigration
    def change
      # no-op
    end
  end
end

# Test helper to access the private #migration_version for specs
class TestMigrationRunner < Luna::MigrationRunner
  def version_for(klass : Luna::BaseMigration.class) : String
    # This can call the private method because it's inside the subclass
    migration_version(klass)
  end
end

# Stub runner so we don't need a DB connection for these unit tests
class StubPendingRunner < Luna::MigrationRunner
  def initialize(@stub_pending : Array(String))
    super(:default, false)
  end

  def pending_versions : Array(String)
    @stub_pending
  end
end

class FailingMigrationHistoryRunner < Luna::MigrationRunner
  private def ensure_schema_migrations(db : DB::Database, dia : Luna::SQL::Dialect)
  end

  protected def read_migrated_versions(db : DB::Database, dia : Luna::SQL::Dialect) : Set(String)
    raise "migration history unavailable"
  end
end

describe Luna::MigrationRunner do
  it "registers migrations via register_on_inherit macro" do
    migrations = Luna::MigrationRunner.migrations

    migrations.any?(&.name.ends_with?("V20250101010101_CreateUsers")).should be_true
    migrations.any?(&.name.ends_with?("CreatePosts20250102020202")).should be_true
  end

  describe "#migration_version" do
    it "extracts version from names like VYYYYMMDDHHMMSS" do
      klass = Luna::Migrations::TestMigrations::V20250101010101_CreateUsers
      runner = TestMigrationRunner.new

      version = runner.version_for(klass)
      version.should eq("20250101010101")
    end

    it "extracts version from any long digit sequence in the name" do
      klass = Luna::Migrations::TestMigrations::CreatePosts20250102020202
      runner = TestMigrationRunner.new

      version = runner.version_for(klass)
      version.should eq("20250102020202")
    end

    it "raises when no version is inferable" do
      klass = Luna::Migrations::TestMigrations::CreateComments
      runner = TestMigrationRunner.new

      expect_raises(Exception, /Cannot infer migration version/) do
        runner.version_for(klass)
      end
    end
  end

  describe "#all_migrations_applied?" do
    it "returns true when there are no pending migrations" do
      runner = StubPendingRunner.new([] of String)
      runner.all_migrations_applied?.should be_true
    end

    it "returns false when there are pending migrations" do
      runner = StubPendingRunner.new(["20250101010101"])
      runner.all_migrations_applied?.should be_false
    end
  end

  it "surfaces migration history read failures with connection context" do
    runner = FailingMigrationHistoryRunner.new(:default, false)

    error = expect_raises(Luna::MigrationHistoryError) do
      runner.pending_versions
    end

    error.to_s.should contain("connection 'default'")
    error.to_s.should contain("migration history unavailable")
  end
end

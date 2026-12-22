#include "duckdb.hpp"
#include "duckdb/execution/physical_plan_generator.hpp"
#include "duckdb/main/client_context.hpp"
#include "duckdb/optimizer/optimizer.hpp"
#include "duckdb/parser/parser.hpp"
#include "duckdb/planner/planner.hpp"
#include "duckdb/planner/subquery/flatten_dependent_join.hpp"

#include <cstdio>
#include <cstdlib>
#include <set>
#include <string>

namespace {

duckdb::unique_ptr<duckdb::MaterializedQueryResult> Run(duckdb::Connection &con, const std::string &sql) {
	auto result = con.Query(sql);
	if (result->HasError()) {
		std::fprintf(stderr, "Query failed: %s\n%s\n", sql.c_str(), result->GetError().c_str());
		std::exit(1);
	}
	std::printf("%s\n%s\n", sql.c_str(), result->ToString().c_str());
	return result;
}

void CheckStaticExtensions(duckdb::Connection &con, int argc, char **argv) {
	auto result = Run(con, "SELECT extension_name FROM duckdb_extensions() "
	                       "WHERE install_mode = 'STATICALLY_LINKED' AND loaded ORDER BY ALL");
	std::set<std::string> linked;
	for (duckdb::idx_t row = 0; row < result->RowCount(); row++) {
		linked.insert(result->GetValue(0, row).ToString());
	}
	for (int i = 1; i < argc; i++) {
		if (linked.count(argv[i]) == 0) {
			std::fprintf(stderr, "Extension %s is not statically linked and loaded\n", argv[i]);
			std::exit(1);
		}
	}
}

// The official Windows duckdb.dll does not export the classes that this function uses.
void PlanWithInternalApi(duckdb::Connection &con) {
	auto &context = *con.context;
	context.RunFunctionInTransaction([&]() {
		duckdb::Parser parser;
		parser.ParseQuery("SELECT range * 2 AS doubled FROM range(10) WHERE range > 4");
		duckdb::Planner planner(context);
		planner.CreatePlan(std::move(parser.statements[0]));
		auto plan = duckdb::FlattenDependentJoins::DecorrelateIndependent(*planner.binder, std::move(planner.plan));
		duckdb::Optimizer optimizer(*planner.binder, context);
		plan = optimizer.Optimize(std::move(plan));
		duckdb::PhysicalPlanGenerator generator(context);
		auto physical_plan = generator.Plan(std::move(plan));
		std::printf("%s\n", physical_plan->Root().ToString().c_str());
	});
}

} // namespace

int main(int argc, char **argv) {
	std::printf("DuckDB %s (%s)\n", duckdb::DuckDB::LibraryVersion(), duckdb::DuckDB::SourceID());
	duckdb::DuckDB db(nullptr);
	duckdb::Connection con(db);
	Run(con, "SET autoinstall_known_extensions = false");
	CheckStaticExtensions(con, argc, argv);
	Run(con, "SELECT json_extract('{\"answer\": 42}', '$.answer') AS answer");
	Run(con, "SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AT TIME ZONE 'America/New_York' AS new_york");
	Run(con, "COPY (SELECT 42 AS answer) TO 'smoke.parquet' (FORMAT parquet)");
	Run(con, "SELECT * FROM 'smoke.parquet'");
	PlanWithInternalApi(con);
	std::printf("Smoke test passed\n");
	return 0;
}

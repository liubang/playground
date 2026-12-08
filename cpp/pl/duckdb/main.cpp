// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/12/08 17:57

#include <duckdb.hpp>
#include <iostream>
#include <string>

int main() {
    duckdb::DuckDB database(nullptr);
    duckdb::Connection connection(database);

    auto result = connection.Query(
        R"(SELECT version() AS version,
                  upper('duckdb') AS name,
                  json_extract('{"answer": 42}', '$.answer')::INTEGER AS answer)");
    if (result->HasError()) {
        std::cerr << result->GetError() << '\n';
        return 1;
    }
    std::cout << result->ToString();

    auto chunk = result->Fetch();
    if (!chunk || chunk->size() != 1 || chunk->GetValue(0, 0).ToString() != "v2.0.1" ||
        chunk->GetValue(1, 0).ToString() != "DUCKDB" || chunk->GetValue(2, 0).ToString() != "42") {
        std::cerr << "Unexpected query result\n";
        return 2;
    }

    auto extensions = connection.Query(
        R"(SELECT extension_name, loaded
           FROM duckdb_extensions()
           WHERE extension_name IN ('core_functions', 'parquet', 'json', 'icu')
           ORDER BY extension_name)");
    if (extensions->HasError()) {
        std::cerr << extensions->GetError() << '\n';
        return 3;
    }
    std::cout << extensions->ToString();

    auto extension_chunk = extensions->Fetch();
    if (!extension_chunk || extension_chunk->size() != 4) {
        std::cerr << "Expected four statically linked extensions\n";
        return 4;
    }
    for (duckdb::idx_t row = 0; row < extension_chunk->size(); ++row) {
        if (!extension_chunk->GetValue(1, row).GetValue<bool>()) {
            std::cerr << "A statically linked extension was not loaded\n";
            return 5;
        }
    }
    return 0;
}

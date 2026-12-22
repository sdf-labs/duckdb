cmake_minimum_required(VERSION 3.16)
project(duckdb_static_smoke CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT DUCKDB_PACKAGE_DIR)
  message(FATAL_ERROR "Set DUCKDB_PACKAGE_DIR to a directory from 'ci.sh package'")
endif()

file(STRINGS "${DUCKDB_PACKAGE_DIR}/BUILD_INFO.txt" build_info)
foreach(line IN LISTS build_info)
  if(line MATCHES "^([a-z_]+)=(.*)$")
    separate_arguments(value UNIX_COMMAND "${CMAKE_MATCH_2}")
    set(BUILD_INFO_${CMAKE_MATCH_1} "${value}")
  endif()
endforeach()

# Link only the system libraries that a Rust program also links. Then a
# library that is missing from system_libs causes a link error here.
if(MSVC)
  set(CMAKE_CXX_STANDARD_LIBRARIES "kernel32.lib advapi32.lib")
endif()

add_executable(smoke smoke.cpp)
target_include_directories(smoke PRIVATE "${DUCKDB_PACKAGE_DIR}/include")
target_compile_definitions(smoke PRIVATE ${BUILD_INFO_defines})
target_link_libraries(smoke PRIVATE "${DUCKDB_PACKAGE_DIR}/${BUILD_INFO_library}" ${BUILD_INFO_system_libs})

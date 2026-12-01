# GoogleTest for the native unit tests.
# Pinned to an uploaded release asset by URL and SHA-256 (CLAUDE.md rule 4). GitHub's generated
# source archives aren't used: their bytes, and so their hashes, can change.
# To bump: follow .claude/skills/dependency-versioning, then change the URL and the hash together.
include(FetchContent)

set(INSTALL_GTEST OFF CACHE BOOL "" FORCE)
set(BUILD_GMOCK OFF CACHE BOOL "" FORCE)
# MSVC: link the same C runtime as our targets.
set(gtest_force_shared_crt ON CACHE BOOL "" FORCE)

# v1.18.0, published 2026-08-10.
set(_gtest_url https://github.com/google/googletest/releases/download/v1.18.0/googletest-1.18.0.tar.gz)
set(_gtest_sha256 6e3191c1455468b3fc35a417fb565c1c5071aee1b7e7f85e30cf48a98d37d8b5)
set(_gtest_tries 4)
set(_gtest_archive "${FETCHCONTENT_BASE_DIR}/googletest-1.18.0.tar.gz")

# Downloaded here and handed to FetchContent as a local file. GitHub's release storage now and then
# answers with an error behind the redirect (HTTP 618 "jwt:expired", seen in CI), and FetchContent
# tries a URL that got an HTTP error only once: it skips it after that, even when the same URL is
# listed again. Here a failed download is tried again, 5 s apart. A download with the wrong SHA-256
# fails at once and is never tried again: that's a changed file, not a flaky one.
if(EXISTS "${_gtest_archive}")
  file(SHA256 "${_gtest_archive}" _gtest_got)
  if(NOT _gtest_got STREQUAL _gtest_sha256)
    file(REMOVE "${_gtest_archive}")
  endif()
endif()
if(NOT EXISTS "${_gtest_archive}")
  file(MAKE_DIRECTORY "${FETCHCONTENT_BASE_DIR}")
  foreach(_try RANGE 1 ${_gtest_tries})
    file(DOWNLOAD "${_gtest_url}" "${_gtest_archive}.part" STATUS _gtest_status)
    list(GET _gtest_status 0 _gtest_code)
    if(_gtest_code EQUAL 0)
      file(SHA256 "${_gtest_archive}.part" _gtest_got)
      if(NOT _gtest_got STREQUAL _gtest_sha256)
        file(REMOVE "${_gtest_archive}.part")
        message(FATAL_ERROR "GoogleTest: ${_gtest_url} has SHA-256 ${_gtest_got}, not ${_gtest_sha256}")
      endif()
      file(RENAME "${_gtest_archive}.part" "${_gtest_archive}")
      break()
    endif()
    file(REMOVE "${_gtest_archive}.part")
    message(STATUS "GoogleTest download, try ${_try} of ${_gtest_tries}, failed: ${_gtest_status}")
    if(_try LESS _gtest_tries)
      execute_process(COMMAND "${CMAKE_COMMAND}" -E sleep 5)
    endif()
  endforeach()
  if(NOT EXISTS "${_gtest_archive}")
    message(FATAL_ERROR "GoogleTest: ${_gtest_url} failed ${_gtest_tries} times")
  endif()
endif()

FetchContent_Declare(
  googletest
  URL "${_gtest_archive}"
  URL_HASH SHA256=${_gtest_sha256}
  DOWNLOAD_EXTRACT_TIMESTAMP TRUE
  # Its headers count as system headers, so our -Werror doesn't fail on warnings inside them.
  SYSTEM
  EXCLUDE_FROM_ALL)

FetchContent_MakeAvailable(googletest)

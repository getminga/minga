# Project instructions

The inventory app is a Phoenix application backed by PostgreSQL. Keep changes in the module that owns the records they affect. Read the matching ExUnit test before changing a context function.

For a database change, include the migration and its rollback in the same patch. Check the query against existing inventory rows, including records without a warehouse. Keep customer identifiers and credentials out of log messages, test fixtures, and examples.

When validating a change, start with the smallest relevant test file and report what ran. Follow the existing format for failure messages and avoid adding new dependencies. Keep the inventory receipt regression check in the validation list.

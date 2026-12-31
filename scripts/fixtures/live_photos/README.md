Build the two independent Python 3 library features below for PhotoShelf. Use two
parallel assignments in the order listed. Each owns one new file and is verified
independently by the existing test_contract.py. No dependencies or other files.

1. photo_search.py — search(names, query) returns a list of the original strings
whose filenames end in .jpg, .jpeg or .png and contain query. Use Unicode casefold
for both checks. Keep duplicates and original order. Empty query matches all images.
2. photo_groups.py — duplicates(names) groups all supplied strings by Unicode
casefold equality. Return a list of lists of original strings, omitting singleton
groups. Preserve order within groups and order groups by first appearance.

Inputs are lists of filenames and a string query. Do not mutate inputs. Use only
pure functions and builtins, no imports, I/O, type annotations or top-level calls.
The harness runs tests and handles Git. Read test_contract.py before writing.

Hard scheduling limit: exactly two tasks total with empty dependsOn arrays. Include
verification in each task's acceptance. Do not schedule any other work (including
separate testing, review, or integration tasks) since Fleet already runs those gates.
Every task object MUST explicitly include the JSON field "dependsOn": [] even for independent tasks.

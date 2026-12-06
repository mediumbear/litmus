<!-- litmus -->
This project uses Litmus: some source files are tangled from documents that
explain them. Run `litmus guide` before changing any file listed in
out/.litmus/maps/. After editing a tangled file, carry the change into the
documents with `litmus untangle -o out`, and write the prose it asks for.
Tangle with `litmus tangle -o out`, and make sure
`litmus check -o out` passes before finishing.
<!-- /litmus -->

pub const Ast = @import("ast/Ast.zig");
/// Cancellable, .instructions are always .empty
pub const AstCheck = @import("AstCheck.zig");

// test root: pulls the test blocks of the imported modules into the build,
// without this `zig build test` collects and runs zero tests
test {
    _ = Ast;
    _ = AstCheck;
}

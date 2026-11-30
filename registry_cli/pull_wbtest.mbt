///|
/// 安全回归：manifest 提供的 digest 不能直接变成 staging 文件名。
fn staging_name_rejected(digest : String) -> Bool {
  try staged_blob_name(digest) |> ignore catch {
    _ => return true
  } noraise {
    _ => ()
  }
  false
}

///|
test "staging blob name rejects traversal in digest" {
  assert_true(staging_name_rejected("sha256:../../../../tmp/evil"))
  assert_true(staging_name_rejected("../..:x"))
  assert_true(staging_name_rejected("sha256:ZZZZ"))
}

///|
test "staging blob name uses validated hex" {
  let hex = "ab".repeat(32)
  let name = staged_blob_name("sha256:\{hex}") catch {
    _ => fail("valid digest must be accepted")
  }
  assert_eq(name, "\{hex}.blob")
}

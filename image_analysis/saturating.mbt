///|
/// 报表里的字节计数用 `Int32`，但层里每条 entry 的 size 也用 `Int32`：
/// 几个大文件相加就会静默回绕成负数，让百分比、排序全部失真。
/// 这里统一用饱和加法：越界钉在 Int32 极值，不再环绕。
pub fn saturating_add(left : Int32, right : Int32) -> Int32 {
  let result = left.to_int64() + right.to_int64()
  if result > 2147483647 {
    2147483647
  } else if result < -2147483648 {
    -2147483648
  } else {
    result.to_int()
  }
}

///|
/// 降序比较：不用 `right - left`（两值异号时会回绕，比较结果反转），
/// 直接比大小再返回 -1 / 0 / 1。
pub fn descending_order(left : Int32, right : Int32) -> Int32 {
  if left > right {
    1
  } else if left < right {
    -1
  } else {
    0
  }
}

///|
/// 饱和减法：`cumulative - min` 同样可能越界（尤其 min 为负时）。
pub fn saturating_sub(left : Int32, right : Int32) -> Int32 {
  let result = left.to_int64() - right.to_int64()
  if result > 2147483647 {
    2147483647
  } else if result < -2147483648 {
    -2147483648
  } else {
    result.to_int()
  }
}

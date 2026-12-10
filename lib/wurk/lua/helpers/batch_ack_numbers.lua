-- HINCRBY cannot atomically commit its result with the witness. Decimal
-- subtraction preserves Redis's integer counts beyond Lua's exact-double range.
local function wurk_validate_count(value)
  if not value or not string.match(value, '^%d+$') then error('invalid success acknowledgement counter') end
  if #value > 19 or (#value == 19 and value > '9223372036854775807') then
    error('success acknowledgement counter exceeds signed integer range')
  end
  return value
end

local function wurk_decrement_count(value)
  wurk_validate_count(value)
  value = string.gsub(value, '^0+', '')
  if value == '' then error('success acknowledgement counter underflow') end
  local digits, borrow = {}, true
  for i = #value, 1, -1 do
    local digit = string.byte(value, i) - 48
    if borrow then
      if digit == 0 then digit = 9 else digit = digit - 1; borrow = false end
    end
    digits[i] = string.char(digit + 48)
  end
  local result = string.gsub(table.concat(digits), '^0+', '')
  return result == '' and '0' or result
end

local function wurk_increment_count(value)
  wurk_validate_count(value)
  value = string.gsub(value, '^0+', '')
  local digits, carry = {}, true
  for i = #value, 1, -1 do
    local digit = string.byte(value, i) - 48
    if carry then
      if digit == 9 then digit = 0 else digit = digit + 1; carry = false end
    end
    digits[i] = string.char(digit + 48)
  end
  local result = table.concat(digits)
  if carry then result = '1' .. result end
  return wurk_validate_count(result)
end

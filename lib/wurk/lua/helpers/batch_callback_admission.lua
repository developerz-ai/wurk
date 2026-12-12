local function wurk_assert_no_callback_admission(batch)
  if redis.call('HEXISTS', batch, '_wurk_callback_admission') == 1 then
    error('WURK callback admission pending ' .. batch)
  end
end

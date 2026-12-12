if Freechat.DB.writable_local_repo?() do
  Freechat.Chat.ensure_default_rooms!()
end

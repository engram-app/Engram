# Phase 2, on NEW (M): a per-user DEK rotation through the operator entry
# point (mix engram.rotate_user_dek runs the same call). It rewraps every
# path and name under a fresh DEK; OLD must decrypt them all after the
# rollback. `args` is "<user_id> <vault_id>".
[uid, _vid] = String.split(args)
IO.puts("ROTATE=#{inspect(Engram.Crypto.UserDekRotation.rotate_user(uid))}")

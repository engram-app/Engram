# Phase 3, on OLD (L): every job worker in the queue, NEW's included, is a
# module OLD has. `args` is the space-separated worker names.
workers = String.split(args)
unknown = Enum.reject(workers, &Code.ensure_loaded?(Module.concat([&1])))
IO.puts("WORKERS_CHECKED=#{length(workers)}")
IO.puts("WORKERS_UNKNOWN=#{Enum.join(unknown, " ")}")

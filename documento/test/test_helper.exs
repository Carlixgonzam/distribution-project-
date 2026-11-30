System.cmd("epmd", ["-daemon"])
ExUnit.start(exclude: [:medicion])

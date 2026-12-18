exclude = [:live] ++ if(System.find_executable("tmux"), do: [], else: [:tmux])
ExUnit.start(exclude: exclude)

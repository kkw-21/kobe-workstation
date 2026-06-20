#!/bin/zsh
set -u

script_dir="${0:A:h}"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) open_youtube_function invoked" >> "$script_dir/open_youtube_function.log"

/usr/bin/open -a "Google Chrome" "https://www.youtube.com/watch?v=UMeJv5qutw0&list=PLm_hIBaQ06quyA2uNbeJMijQ7e_8II1j8&index=60"

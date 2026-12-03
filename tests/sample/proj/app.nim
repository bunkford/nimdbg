## Fifth sample for the nimdbg tests: a config file that belongs to the main
## file alone, and a module found through --path that is debugged on request.
import pkgx/tool

when defined(special): echo "special on"
echo triple(2)

from functools import cache

import function_app


@cache
def registered_functions():
    """Return app functions keyed by name, calling get_functions() once per process."""
    # azure-functions FunctionApp.get_functions() validates names against a persistent
    # functions_bindings dict, so a second call in the same process raises ValueError.
    return {fn.get_function_name(): fn for fn in function_app.app.get_functions()}

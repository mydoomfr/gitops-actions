# Host and path of a git URL, whatever its scheme, user, port and .git suffix
def repository: ascii_downcase | sub("^[a-z+]+://"; "") | sub("^[^/@]*@"; "") | sub(":[0-9]+/"; "/")
  | sub(":"; "/") | rtrimstr("/") | rtrimstr(".git");

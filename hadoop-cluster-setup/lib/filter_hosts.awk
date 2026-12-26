# 从现有 /etc/hosts 中移除旧的托管块，以及集群主机名在任何位置出现的旧映射。
# 参数: names="master slave1 ..."  begin="开始标记"  end="结束标记"
# 输入: 原 /etc/hosts；输出: 清理后的内容（托管块由 configure-node.sh 追加）。
BEGIN {
    n = split(names, list, " ")
    for (i = 1; i <= n; i++) {
        managed[list[i]] = 1
    }
    inside = 0
}

$0 == begin {
    inside = 1
    next
}

$0 == end {
    inside = 0
    next
}

inside {
    next
}

/^[[:space:]]*#/ || NF < 2 {
    print
    next
}

{
    out = $1
    kept = 0
    for (i = 2; i <= NF; i++) {
        if ($i ~ /^#/) {
            for (j = i; j <= NF; j++) {
                out = out " " $j
            }
            break
        }
        if (!($i in managed)) {
            out = out " " $i
            kept++
        }
    }
    if (kept > 0) {
        print out
    }
}

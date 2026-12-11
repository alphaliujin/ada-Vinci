package main

// 被控端机器 token：与控制端 app token 共用通用 hashed-token 存储
// （见 hashedtokens.go），仅路径/上限/种类/前缀不同。
// token 明文为 "A-" + 64 位十六进制；服务器只保存 SHA-256 摘要。

const (
	maxMachineTokens   = 100
	machineTokenPrefix = "A-"
)

// errMachineTokenLimit 与被控端上限错误保持同一变量，测试按身份比较。
var errMachineTokenLimit = errTokenLimit

// machineTokenEntry 是通用类型的别名，便于被控端代码表达意图。
type machineTokenEntry = tokenEntry

// loadMachineTokenStore 读取被控端 token 存储文件；文件不存在时返回空存储。
func loadMachineTokenStore(path string) (*hashedTokenStore, error) {
	return loadHashedTokenStore(path, maxMachineTokens, "被控端令牌", machineTokenPrefix)
}

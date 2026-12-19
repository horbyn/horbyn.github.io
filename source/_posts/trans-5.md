---
title: C++ 中惯用的事件循环（译文）
date: 2026-12-10 22:34:36
excerpt: 从零实现一个惯用的 C++ 事件循环，涵盖 std::function、条件变量与双重缓冲
tags: translation
---

> 原文地址：[Idiomatic Event Loop in C++](https://tony-space.medium.com/idiomatic-event-loop-in-c-edfb9ca5a862)
> 作者：Anton Vasin ｜ 发布时间：2022 年 5 月 10 日

![Actor Model based on Event Loop (image by Akka)](https://miro.medium.com/v2/resize:fit:522/format:webp/1*2ztFnUcVqB4xZJwSejwbFA.png)

# 介绍

今天我想要告诉你的是，如何实现一个简单高效且广为人知的并发模型，即事件循环。虽然已经有一些实现这种模型的非常好用的第三方库，但要使用往往是过度复杂了。有时候，我们只需要一个由 C++11 标准库元素构成的、小巧而地道的方案，而不是一把万能的多功能工具

# 事件循环作为一个工具

第一个例子是，试想你有一堆类，它们最初没有为多线程环境考虑。可能因为它们从一个过时的系统中继承过来，也可能它们是你现在设计的新类，不想在里面加入一堆 mutex 把整个类搞得过度复杂。但你又需要在不同线程中访问这些类，而且还需要尽可能简单

第二种能真正发挥这个模式价值的场景是，当你有一个全局对象，用 mutex 去保护它不现实、甚至根本不可能。以 OpenGL 上下文为例，并没有像 DirectX 11 中的 *ID3D11Device* 或 Vulkan 中的 *VkInstance* 那样的 “上下文” 类/结构/类型。上下文本身是全局的，但只对当前线程而言。它是通过线程局部存储（Thread Local Storage）独占的。所以每次你尝试改变 OpenGL 状态时，从哪个线程发起 OpenGL 函数调用就至关重要。在这种情况下，如果你有一个专门的线程来加载资源（图片、几何形状等），然后你想将加载的数据从加载线程转移到拥有渲染上下文的线程，麻烦就来了

上述两种情况中，让其他线程 “看见” 一个共享对象是非常重要的，但是真正访问这个对象就需要一个专门的线程来进行

现在总结一下，可以考虑将事件循环作为 mutex 的一个替代。这两种机制都在以一种不同方式来串行访问一个受保护的对象

# TL;DR; 直接看代码

下面是一个使用示例：

```c
#include <iostream>
int main()
{
 {
  EventLoop eventLoop;
  
  eventLoop.enqueue([]
  {
   std::cout << "message from a different thread\n";
  });
  
  std::cout << "prints before or after the message above\n";
 }
 
 std::cout << "guaranteed to be printed the last\n";
}
```

以及实现本身：

```c
#include <condition_variable>
#include <functional>
#include <future>
#include <thread>
#include <vector>
class EventLoop
{
public:
 using callable_t = std::function<void()>;
 
 EventLoop() = default;
 EventLoop(const EventLoop&) = delete;
 EventLoop(EventLoop&&) noexcept = delete;
 ~EventLoop() noexcept
 {
  enqueue([this]
  {
   m_running = false;
  });
  m_thread.join();
 }
 
 EventLoop& operator= (const EventLoop&) = delete;
 EventLoop& operator= (EventLoop&&) noexcept = delete;
 
 void enqueue(callable_t&& callable) noexcept
 {
  {
   std::lock_guard<std::mutex> guard(m_mutex);
   m_writeBuffer.emplace_back(std::move(callable));
  }
  m_condVar.notify_one();
 }
 
private:
 std::vector<callable_t> m_writeBuffer;
 std::mutex m_mutex;
 std::condition_variable m_condVar;
 bool m_running{ true };
 std::thread m_thread{ &EventLoop::threadFunc, this };
 
 void threadFunc() noexcept
 {
  std::vector<callable_t> readBuffer;
  
  while (m_running)
  {
   {
    std::unique_lock<std::mutex> lock(m_mutex);
    m_condVar.wait(lock, [this]
    {
     return !m_writeBuffer.empty();
    });
    std::swap(readBuffer, m_writeBuffer);
   }
   
   for (callable_t& func : readBuffer)
   {
    func();
   }
   
   readBuffer.clear();
  }
 }
};
```

# 基础的实现

这个实现是相当精简的，但就是要这么简单直接。现在来看看它到底有多特别，到底有多高效

## `std::function` 的能力

`std::function<R(Args...)>` 真的非常厉害，用了两个很重要的特性来让我们方便地使用 —— 类型擦除（Type erasure）和小对象优化（Small-Object Optimization）

类型擦除允许保存我们能够调用的任何方法（call operator），我用了 *callable_t* 来定义。它可以是 C 风格的函数，也可以是一个 functor，也可以是一个 lambda 表达式（包括泛型 lambda 表达式）

因为这里 callable_t 可以定义内部数据，比如像 functor 里的成员或者 lambda 的捕获表达式，`std::function` 也必须内部保存所有数据。为了避免或者最小化用到堆分配，如果 `callable_t` 足够小，`std::function` 就可以把它就地存储。"足够小" 取决于具体的实现。如果它放不进内部存储，就会退而求其次发生堆分配。这本质上就是小对象优化

知道这些以后，你就可以定义一个 `std::vector` 来保存 `std::function`，用后者来保存数据和指向 *vtables* 的指针，这在大部分情况下都是一块连续的内存块。这就是我们的类里面的第一个成员 —— `std::vector<callable_t> m_writeBuffer` 

## `std::condition_variable` 的能力

条件变量是一个同步原语，可以让一个线程通过 `wait()` 推迟自己的执行，直到另一个线程通过 `notify_one()` 唤醒它。但如果第二个线程已经调用了 `notify_one()`，之后才轮到第一个线程调用 `wait()`，会发生什么呢？如果你用一个更简单的同步原语，比如 [Win32 事件对象](https://docs.microsoft.com/en-us/windows/win32/sync/event-objects)，那么第一个线程完全看不到任何其他线程的通知。在这种情况下，这个线程永久处于睡眠状态，导致你的程序死锁。幸运的是 `std::condition_variable` 会聪明一点点，它故意让你通过 mutex 锁住某些状态。当你持有已经上锁的 mutex 时，`std::condition_variable` 期望你先检查状态，是否第一个线程已经陷入睡眠，是否条件已经满足并且这个线程可以往下执行。如果发现线程需要被推迟，接下来的事情需要着重关注。你注意到 `wait()` 函数接受那个上锁的 mutex 了吗？这是因为 `wait()` 会请求你的操作系统做以下事情：

1. 原子地解锁 mutex 并且推迟线程执行
2. 当出现 `notify_one()`/`notify_all()` 的时候，原子地解锁 mutex 并且恢复线程

我这里说的 “原子地” 可能和你想的不一样，这是操作系统线程调度器的一个特征，而不是处理器这个硬件。你不能通过原子变量模拟它的行为

有时候操作系统可能会无故（spontaneously）唤醒等待中的线程，这叫做 “虚假唤醒”（spurious wakeups）。其中有些原因这里就不说了，但你在编程的时候你要能应付这件事。所以如果一个线程已经被唤醒了，你就需要重新检查它的条件，这就是为什么我传递了一个谓词（predicate）到 `wait()`。这个版本的 `wait()` 在陷入睡眠之前以及唤醒之后立即测试条件，详见 [这个链接](https://en.cppreference.com/w/cpp/thread/condition_variable/wait)

你可以看到我们必须定义一个由 mutex 保护的状态，因此，第二个线程应该做这些事：

1. mutex 上锁，修改共享状态，然后 mutex 解锁
2. 通知第一个线程

这就是 `enqueue()` 实际上定义的逻辑。一些开发者在持有 mutex 的时候调用 `notify_one()`，这不算错，但会让整个方案变得低效。为了避免额外的同步开销，只需要确保在你释放 mutex 之后调用 `notify_one()` 就行了。你可以看一下 [这篇文章](https://en.cppreference.com/w/cpp/thread/condition_variable/notify_one) 来理解这个问题

# 双重缓冲的能力

真正让这个实现变得特别高效的是我们定义了两个缓冲区，你可能已经注意到我正在交换 *readBuffer* 和 *m_writeBuffer*，这是在 mutex 上锁的时候进行的。`std::swap()` 只是简单地将两个 vector 的指针进行交换，这是一个极快的操作。交换之后 `m_writeBuffer` 就变为空，等待下一次填充数据。紧接在 `std::swap()` 之后是代码块结束，此时 mutex 解锁

现在的情况是，写缓冲区被填充同时，读缓冲区还在处理中。两个过程可以同时进行，互不干扰。处理结束后，我们清空读缓冲。注意，清空 `std::vector`  不会释放底层存储。所以当我们快速交换这两个缓冲区时，底层的存储又会被写缓冲区填满

当你在调用 `enqueue()` 的时候，因为 `callable_t` 足够小，所以构造时不涉及堆分配。把这个 *callable_t* 插入那个在清空之后但仍有存储空间的 vector 中几乎不产生开销。那为什么要上锁呢？事实证明，现代 mutex 会把原子 spin-locks 作为第一步，经过若干次迭代之后，才会要求操作系统推迟该线程。所以如果你在 *lock()* 和 *unlock()* 之间做的事情非常快，操作系统甚至感知不到。*notify_one()* 在设计上也被优化为：在 mutex 不上锁时调用会很快，所以这里你不必烦恼。最终 *enqueue()* 平均来看非常快，也让 *wait()* 很快，因为我们只是检查 *m_writeBuffer* 是否非空，然后进行交换

# 关于 noexcept 的几点说明

你可能想知道为什么我到处用 *noexcept* 关键字。[ISO C++ Core Guidelines](https://isocpp.github.io/CppCoreGuidelines/CppCoreGuidelines#Rf-noexcept) 里有一个非常好的解释，说明了为什么你至少应该考虑使用它。以 _enqueue()_ 函数为例。这里有 vector 的插入操作，它可能抛出 _std::bad_alloc_，此时就是灾难性的。可能是系统内存不足，这会导致其他什么地方地方出现崩溃；也可能是你推送了太多任务，工作线程根本处理不过来，这实际上是设计方案缺陷。系统内存不足甚至可能导致无法抛出关于 "内存不足" 的异常，因为 _throw_ 本身也会使用堆分配。[同样的逻辑也适用于析构](https://isocpp.github.io/CppCoreGuidelines/CppCoreGuidelines#Rc-dtor-noexcept)。另外，我还强制 _callable_t_ 以右值引用形式传入 _enqueue()_ 函数。这样一来，如果 _callable_t_ 构造失败，就会发生在 Event Loop 类之外

线程入口函数的情况则不同。可惜的是，我们无法把 _callable_t_ 声明为 _std::function<void() noexcept>_ 来强制捕获所有异常。所以如果代码实现抛出了异常，我们就无法妥善处理它。我不确定由事件循环捕获所有异常是不是一个合适的策略。我个人更倾向于直接自动 _std::terminate()_。不过这由你来决定

# 如果以上实现不能满足你

如果只有 _enqueue()_ 函数还不够，你还想更好用的实现，我这里有几个解决方案

## enqueueSync()

先看一个简单的例子，说明 _enqueueSync()_ 的作用和用法：

```cpp
std::cout << eventLoop.enqueueSync([](const int& x, int&& y, int z) { return x + y + z; }, 1, 2, 3);
```

实现如下：

```cpp
template<typename Func, typename... Args>
auto enqueueSync(Func&& callable, Args&& ...args)
{
 if (std::this_thread::get_id() == m_thread.get_id())
 {
  return std::invoke(
   std::forward<Func>(callable),
   std::forward<Args>(args)...);
 }
 
 using return_type = std::invoke_result_t<Func, Args...>;
 using packaged_task_type =
  std::packaged_task<return_type(Args&&...)>;
 
 packaged_task_type task(std::forward<Func>(callable));
 
 enqueue([&]
 {
  task(std::forward<Args>(args)...);
 });
 
 return task.get_future().get();
}
```

第一个 _if_ 条件是用来防止死锁的。有时你可能会遇到这种情况：某个同步任务试图调用另一个 同步任务，从而导致死锁

我这里还把 _std::packaged_task_ 和 _std::future_ 结合使用。这是一种很好的方式，可以借助 _std::future_ 把函数调用结果跨线程传递，包括其中发生的所有异常。注意，_enqueueSync()_ 函数正是出于这个目的才没有被声明为 _noexcept_

## enqueueAsync()

上一个例子使用了 _std::future_。有时你会发现，比起阻塞在这里等待它，拿到它之后去做其他时间更有价值。下面是一个 _enqueueAsync()_ 的用法示例：

```cpp
std::future<int> result = eventLoop.enqueueAsync([](int x, int y)
{
  return x + y;
}, 1, 2);
//
//do some heavy work here
//
std::cout << result.get();
```

实现如下：

```cpp
template<typename Func, typename... Args>
[[nodiscard]] auto enqueueAsync(Func&& callable, Args&& ...args)
{
 using return_type = std::invoke_result_t<Func, Args...>;
 using packaged_task_type =
  std::packaged_task<return_type()>;
 
 auto taskPtr = std::make_shared<packaged_task_type>(std::bind(
  std::forward<Func>(callable), std::forward<Args>(args)...));
 
 enqueue(std::bind(&packaged_task_type::operator(), taskPtr));
 
 return taskPtr->get_future();
}
```

这里有几点说明

首先，如你所见，这里没有考虑死锁，因为我们不可能预知结果会在何时、何地被使用。所以如何正确调用这个方法，取决于 caller

其次，我们在这里使用了 _std::shared_ptr_。这是为了绕开 _std::packaged_task_ 只能移动的限制，而 _std::function_ 要求底层对象必须是可复制的

最后，我们使用 _std::bind_ 来复制或移动所有参数，因为我们不知道它们的生命周期。这是为了防止 dangling references。如果你确实想通过引用把一个对象传给 _enqueueAsync()_，可以在定义 lambda 时用 [&] 捕获它，或者使用 _std::ref()_ 或者 _std::cref()_

# 示例

## 串行访问

假设有一个不是线程安全的银行账号对象

```cpp
struct IBankAccount
{
 virtual ~IBankAccount() = default;
 virtual void pay(unsigned amount) noexcept = 0;
 virtual void acquire(unsigned amount) noexcept = 0;
 virtual long long balance() const noexcept = 0;
};

class ThreadUnsafeAccount : public IBankAccount
{
public:
 ThreadUnsafeAccount(long long balance) : m_balance(balance)
 {
 }
 void pay(unsigned amount) noexcept override
 {
  m_balance -= amount;
 }
 void acquire(unsigned amount) noexcept override
 {
  m_balance += amount;
 }
 long long balance() const noexcept override
 {
  return m_balance;
 }
private:
 long long m_balance;
};
```

如果我们像下面这样用一个 wrapper 把它包起来，就可以在多线程环境中使用了

```cpp
class ThreadSafeAccount : public IBankAccount
{
public:
 ThreadSafeAccount(
  std::shared_ptr<EventLoop> eventLoop,
  std::shared_ptr<IBankAccount> unknownBankAccount) : 
  m_eventLoop(std::move(eventLoop)),
  m_unknownBankAccount(std::move(unknownBankAccount))
 {
 }
 
 void pay(unsigned amount) noexcept override
 {
  //don't use this alternative because [=] or [&] captures this,
  //but not std::shared_ptr.
  //m_eventLoop->enqueue([=]()
  //{
  // m_unknownBankAccount->pay(amount);
  //});
  
  //use this alternative instead
  m_eventLoop->enqueue(std::bind(
   &IBankAccount::pay, m_unknownBankAccount, amount));
 }
 void acquire(unsigned amount) noexcept override
 {
  m_eventLoop->enqueue(std::bind(
   &IBankAccount::acquire, m_unknownBankAccount, amount));
 }
 long long balance() const noexcept override
 {
  //capturing via [&] is perfectly valid here
  return m_eventLoop->enqueueSync([&]
  {
   return m_unknownBankAccount->balance();
  });
  
  //or you can use this variant for consistency
  //return m_eventLoop->enqueueSync(
  // &IBankAccount::balance, m_unknownBankAccount);
 }
private:
 std::shared_ptr<EventLoop> m_eventLoop;
 std::shared_ptr<IBankAccount> m_unknownBankAccount;
};
```

现在你可以通过 wrapper 从多个线程使用这个原本不是线程安全的的银行账户对象，而不用担心资源竞争

```cpp
int main()
{
 auto eventLoop = std::make_shared<EventLoop>();
 auto bankAccount = std::make_shared<ThreadUnsafeAccount>(100'000);
 
 std::thread buy = std::thread([](std::unique_ptr<IBankAccount> account)
 {
  for (int i = 1; i <= 10; ++i)
  {
   account->pay(i);
  }
 }, std::make_unique<ThreadSafeAccount>(eventLoop, bankAccount));
 
 std::thread sell = std::thread([](std::unique_ptr<IBankAccount> account)
 {
  for (int i = 1; i <= 10; ++i)
  {
   account->acquire(i);
  }
 }, std::make_unique<ThreadSafeAccount>(eventLoop, bankAccount));
 
 buy.join();
 sell.join();
 
 std::cout << bankAccount->balance() << '\n';
}
```

值得注意的是，wrapper 对象本身就是线程安全的，所以你可以放心地在多个线程之间共享它

```cpp
int main()
{
 ThreadSafeAccount safeAccount(
  std::make_shared<EventLoop>(),
  std::make_shared<ThreadUnsafeAccount>(100'000));
  
  
 std::thread buy = std::thread([&]()
 {
  for (int i = 1; i <= 10; ++i)
  {
   safeAccount.pay(i);
  }
 });
 
 std::thread sell = std::thread([&]()
 {
  for (int i = 1; i <= 10; ++i)
  {
   safeAccount.acquire(i);
  }
 });
 
 buy.join();
 sell.join();
 
 std::cout << safeAccount.balance() << '\n';
}
```

如果你资历老，你可能觉得很熟悉，你的感觉没错。这就是一个完全手撸的 [Single-Threaded Apartment](https://docs.microsoft.com/en-us/windows/win32/com/single-threaded-apartments)，或者说是一个极度简化版的 [QEventLoop](https://doc.qt.io/qt-5/qeventloop.html)

## 事件处理函数

假设你需要构建一个基于消息的系统，它要为每种消息类型提供专门的 handler。每种类型的消息都应由一个特定的 handler 处理。然而，消息可能来自任意线程。一个典型的例子就是 GUI —— 鼠标点击、按钮点击以及诸如此类的事件。你可以用这个基础的事件循环这样实现它

首先，声明 event 及其触发器：

```cpp
std::function<void(std::vector<char>)> OnNetworkEvent;

void emitNetworkEvent(EventLoop& loop, std::vector<char> data)
{
 if (!OnNetworkEvent) return;
 
 loop.enqueue(std::bind(std::ref(OnNetworkEvent), std::move(data)));
}
```

然后只需注册你的 handler，并开始从不同线程触发它：

```cpp
int main()
{
 //registering event handler
 OnNetworkEvent = [](std::vector<char>& message)
 {
  std::cout << message.size() << ' ';
 };
 
 EventLoop loop;
 
 //let's trigger the event from different threads
 std::thread t1 = std::thread([](EventLoop& loop)
 {
  for (std::size_t i = 0; i < 10; ++i)
  {
   emitNetworkEvent(loop, std::vector<char>(i));
  }
 }, std::ref(loop));
 
 std::thread t2 = std::thread([](EventLoop& loop)
 {
  for (int i = 10; i < 20; ++i)
  {
   emitNetworkEvent(loop, std::vector<char>(i));
  }
 }, std::ref(loop));
 
 for (int i = 20; i < 30; ++i)
 {
  emitNetworkEvent(loop, std::vector<char>(i));
 }
 
 t1.join();
 t2.join();
 
 loop.enqueue([]
 {
  std::cout << std::endl;
 });
}
```

# 结论

我希望我给你介绍了一个新工具，只需添加几行代码就能让你的工作更轻松。当然，它不是一个万能工具，但在大多数情况下，你根本不需要 _enqueue()_ 或 _enqueueSync()_ 之外的东西

对于更复杂的使用场景，比如给消息增加优先级，也许最好考虑另一种实现。你其实可以直接把 _std::vector_ 换成 _std::priority_queue_，但这也意味着你应当只保留 _enqueue()_ 函数

感谢阅读

// 监听插件图标的点击事件
chrome.action.onClicked.addListener(async (tab) => {
    try {
      // 在当前标签页执行复制功能
      await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        function: () => {
          // 显示提示消息的函数
          function showNotification(message) {
            const notification = document.createElement('div');
            notification.textContent = message;
            notification.style.cssText = `
              position: fixed;
              top: 20px;
              left: 50%;
              transform: translateX(-50%);
              background: #333;
              color: white;
              padding: 10px 20px;
              border-radius: 4px;
              z-index: 9999;
              box-shadow: 0 2px 5px rgba(0,0,0,0.2);
            `;
            
            document.body.appendChild(notification);
            
            // 2秒后自动消失
            setTimeout(() => {
              notification.remove();
            }, 2000);
          }
  
          // 获取选中的文字
          const selectedText = window.getSelection().toString();
          
          if (selectedText) {
            // 将文字写入剪贴板
            navigator.clipboard.writeText(selectedText)
              .then(() => {
                showNotification('文字已复制到剪贴板！');
              })
              .catch(err => {
                console.error('复制失败:', err);
                showNotification('复制失败，请重试');
                
              });
          } else {
            showNotification('请先选择要复制的文字');
            console.log('请先选择要复制的文字');
          }
        }
      });
    } catch (err) {
      console.error('执行脚本失败:', err);
    }
  });
